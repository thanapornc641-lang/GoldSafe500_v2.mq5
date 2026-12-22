
//+------------------------------------------------------------------+
//| GoldSafe500 V2.0                                                 |
//| XAUUSD Expert Advisor for MetaTrader 5                           |
//| Capital protection first                                         |
//+------------------------------------------------------------------+
#property strict
#property version "2.00"
#property description "GoldSafe500 - Risk Controlled EA"

#include <Trade/Trade.mqh>
CTrade trade;

//--- Risk management
input double RiskPercent       = 0.5;
input double DailyLossLimit    = 1.0;
input double WeeklyLossLimit   = 3.0;
input double MaxDrawdown       = 5.0;

//--- Strategy
input int FastEMA              = 20;
input int SlowEMA              = 50;
input int TrendEMA             = 200;
input int ATRPeriod            = 14;

input double ATRMultiplier     = 1.5;
input double RewardRisk        = 2.0;

//--- Trading settings
input ulong MagicNumber        = 26012201;
input int MaxSpreadPoints      = 100;
input int SlippagePoints       = 30;

//--- Indicator handles
int hFastEMA  = INVALID_HANDLE;
int hSlowEMA  = INVALID_HANDLE;
int hTrendEMA = INVALID_HANDLE;
int hATR      = INVALID_HANDLE;

datetime lastBarTime = 0;

//--- Equity protection
double initialEquity = 0;
double dailyEquity   = 0;
double weeklyEquity  = 0;

int currentDay  = -1;
int currentWeek = -1;

string gvPrefix;

//+------------------------------------------------------------------+
//| Load or save persistent values                                   |
//+------------------------------------------------------------------+
double LoadValue(string name, double fallback)
{
   if(GlobalVariableCheck(name))
      return GlobalVariableGet(name);

   GlobalVariableSet(name, fallback);
   return fallback;
}

//+------------------------------------------------------------------+
//| Initialize                                                       |
//+------------------------------------------------------------------+
int OnInit()
{
   if(_Period != PERIOD_M15)
   {
      Print("Please attach EA to M15 chart.");
      return INIT_FAILED;
   }

   if(RiskPercent <= 0 || RiskPercent > 0.5 ||
      ATRMultiplier <= 0 || RewardRisk <= 0)
   {
      Print("Invalid risk or strategy settings.");
      return INIT_PARAMETERS_INCORRECT;
   }

   hFastEMA = iMA(_Symbol, PERIOD_M15,
                  FastEMA, 0, MODE_EMA, PRICE_CLOSE);

   hSlowEMA = iMA(_Symbol, PERIOD_M15,
                  SlowEMA, 0, MODE_EMA, PRICE_CLOSE);

   hTrendEMA = iMA(_Symbol, PERIOD_H1,
                   TrendEMA, 0, MODE_EMA, PRICE_CLOSE);

   hATR = iATR(_Symbol, PERIOD_M15, ATRPeriod);

   if(hFastEMA == INVALID_HANDLE ||
      hSlowEMA == INVALID_HANDLE ||
      hTrendEMA == INVALID_HANDLE ||
      hATR == INVALID_HANDLE)
   {
      Print("Indicator initialization failed.");
      return INIT_FAILED;
   }

   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(SlippagePoints);
   trade.SetTypeFillingBySymbol(_Symbol);

   gvPrefix = "GS500_" +
      IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN)) +
      "_" + IntegerToString((long)MagicNumber);

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);

   initialEquity = LoadValue(gvPrefix+"_INITIAL", equity);
   dailyEquity   = LoadValue(gvPrefix+"_DAILY", equity);
   weeklyEquity  = LoadValue(gvPrefix+"_WEEKLY", equity);

   currentDay  = (int)LoadValue(gvPrefix+"_DAY", -1);
   currentWeek = (int)LoadValue(gvPrefix+"_WEEK", -1);

   UpdatePeriods();

   Print("GoldSafe500 V2.0 initialized.");
   Print("Account currency: ",
         AccountInfoString(ACCOUNT_CURRENCY));
   Print("Risk per trade: ", RiskPercent, "%");

   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Release indicators                                               |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(hFastEMA != INVALID_HANDLE)
      IndicatorRelease(hFastEMA);

   if(hSlowEMA != INVALID_HANDLE)
      IndicatorRelease(hSlowEMA);

   if(hTrendEMA != INVALID_HANDLE)
      IndicatorRelease(hTrendEMA);

   if(hATR != INVALID_HANDLE)
      IndicatorRelease(hATR);
}

//+------------------------------------------------------------------+
//| Update daily and weekly equity reference                         |
//+------------------------------------------------------------------+
void UpdatePeriods()
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);

   int dayKey = dt.year*1000 + dt.day_of_year;

   datetime monday = TimeCurrent()
      - ((dt.day_of_week+6)%7)*86400;

   MqlDateTime wt;
   TimeToStruct(monday, wt);

   int weekKey = wt.year*1000 + wt.day_of_year;

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);

   if(dayKey != currentDay)
   {
      currentDay = dayKey;
      dailyEquity = equity;

      GlobalVariableSet(gvPrefix+"_DAY", dayKey);
      GlobalVariableSet(gvPrefix+"_DAILY", equity);
   }

   if(weekKey != currentWeek)
   {
      currentWeek = weekKey;
      weeklyEquity = equity;

      GlobalVariableSet(gvPrefix+"_WEEK", weekKey);
      GlobalVariableSet(gvPrefix+"_WEEKLY", equity);
   }
}

//+------------------------------------------------------------------+
//| Check account protection                                         |
//+------------------------------------------------------------------+
bool RiskAllowed()
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);

   if(initialEquity <= 0 || dailyEquity <= 0 ||
      weeklyEquity <= 0)
      return false;

   if(equity <= initialEquity*(1-MaxDrawdown/100.0))
   {
      Print("Maximum drawdown reached.");
      return false;
   }

   if(equity <= dailyEquity*(1-DailyLossLimit/100.0))
   {
      Print("Daily loss limit reached.");
      return false;
   }

   if(equity <= weeklyEquity*(1-WeeklyLossLimit/100.0))
   {
      Print("Weekly loss limit reached.");
      return false;
   }

   return true;
}

//+------------------------------------------------------------------+
//| Check existing EA position                                       |
//+------------------------------------------------------------------+
bool HasOpenPosition()
{
   for(int i=PositionsTotal()-1; i>=0; i--)
   {
      ulong ticket = PositionGetTicket(i);

      if(ticket == 0)
         continue;

      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC) == MagicNumber)
         return true;
   }

   return false;
}

//+------------------------------------------------------------------+
//| Calculate lot based on monetary risk                             |
//+------------------------------------------------------------------+
double CalculateLot(double entry, double sl,
                    ENUM_ORDER_TYPE orderType)
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double riskMoney = equity*RiskPercent/100.0;

   double loss = 0;

   if(!OrderCalcProfit(orderType, _Symbol, 1.0,
                       entry, sl, loss))
   {
      Print("OrderCalcProfit failed: ", GetLastError());
      return 0;
   }

   double lossPerLot = MathAbs(loss);

   if(lossPerLot <= 0)
      return 0;

   double lot = riskMoney/lossPerLot;

   double minLot =
      SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);

   double maxLot =
      SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);

   double step =
      SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(step <= 0 || lot < minLot)
   {
      Print("Skipped: minimum lot exceeds risk budget.");
      return 0;
   }

   lot = MathMin(lot, maxLot);
   lot = MathFloor(lot/step)*step;

   int digits = 0;
   double temp = step;

   while(temp < 1.0 && digits < 8)
   {
      temp *= 10.0;
      digits++;
   }

   lot = NormalizeDouble(lot, digits);

   double actualLoss = 0;

   if(!OrderCalcProfit(orderType, _Symbol, lot,
                       entry, sl, actualLoss))
      return 0;

   if(MathAbs(actualLoss) > riskMoney)
   {
      Print("Skipped: risk exceeds budget.");
      return 0;
   }

   return lot;
}

//+------------------------------------------------------------------+
//| Main trading function                                            |
//+------------------------------------------------------------------+
void OnTick()
{
   UpdatePeriods();

   if(HasOpenPosition())
      return;

   if(!RiskAllowed())
      return;

   // Check spread
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   if(ask <= 0 || bid <= 0)
      return;

   if((ask-bid)/_Point > MaxSpreadPoints)
      return;

   // Process once per new M15 candle
   datetime barTime = iTime(_Symbol, PERIOD_M15, 0);

   if(barTime == 0 || barTime == lastBarTime)
      return;

   lastBarTime = barTime;

   double fast[], slow[], trend[], atr[];

   ArraySetAsSeries(fast, true);
   ArraySetAsSeries(slow, true);
   ArraySetAsSeries(trend, true);
   ArraySetAsSeries(atr, true);

   if(CopyBuffer(hFastEMA, 0, 1, 2, fast) < 2 ||
      CopyBuffer(hSlowEMA, 0, 1, 2, slow) < 2 ||
      CopyBuffer(hTrendEMA, 0, 1, 1, trend) < 1 ||
      CopyBuffer(hATR, 0, 1, 1, atr) < 1)
      return;

   if(atr[0] <= 0)
      return;

   double close1 = iClose(_Symbol, PERIOD_M15, 1);
   double open1  = iOpen(_Symbol, PERIOD_M15, 1);
   double low1   = iLow(_Symbol, PERIOD_M15, 1);
   double high1  = iHigh(_Symbol, PERIOD_M15, 1);

   double low2  = iLow(_Symbol, PERIOD_M15, 2);
   double high2 = iHigh(_Symbol, PERIOD_M15, 2);

   double h1Close = iClose(_Symbol, PERIOD_H1, 1);

   bool upTrend =
      h1Close > trend[0] &&
      fast[0] > slow[0];

   bool downTrend =
      h1Close < trend[0] &&
      fast[0] < slow[0];

   bool buySignal =
      upTrend &&
      low1 <= fast[0] &&
      close1 > fast[0] &&
      close1 > open1 &&
      low2 <= fast[1];

   bool sellSignal =
      downTrend &&
      high1 >= fast[0] &&
      close1 < fast[0] &&
      close1 < open1 &&
      high2 >= fast[1];

   double minStop =
      SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL)
      *_Point;

   double stopDistance = MathMax(
      atr[0]*ATRMultiplier,
      minStop + 2*_Point
   );

   if(buySignal)
   {
      ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

      double sl = NormalizeDouble(
         ask-stopDistance, _Digits);

      double tp = NormalizeDouble(
         ask+stopDistance*RewardRisk, _Digits);

      double lot = CalculateLot(
         ask, sl, ORDER_TYPE_BUY);

      if(lot > 0)
      {
         if(!trade.Buy(lot, _Symbol, 0, sl, tp,
                       "GoldSafe500 Buy"))
            Print("Buy failed: ",
                  trade.ResultRetcodeDescription());
      }
   }
   else if(sellSignal)
   {
      bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

      double sl = NormalizeDouble(
         bid+stopDistance, _Digits);

      double tp = NormalizeDouble(
         bid-stopDistance*RewardRisk, _Digits);

      double lot = CalculateLot(
         bid, sl, ORDER_TYPE_SELL);

      if(lot > 0)
      {
         if(!trade.Sell(lot, _Symbol, 0, sl, tp,
                        "GoldSafe500 Sell"))
            Print("Sell failed: ",
                  trade.ResultRetcodeDescription());
      }
   }
}
//+------------------------------------------------------------------+
