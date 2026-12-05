#property strict
#include <Trade/Trade.mqh>

input ENUM_TIMEFRAMES SignalTimeframe = PERIOD_M15;
input int FastEMA = 20;
input int SlowEMA = 50;
input int ATRPeriod = 14;
input double ATRMultiplier = 1.5;
input double RewardRisk = 2.0;
input double RiskPercent = 0.5;
input int MaxSpreadPoints = 20;
input int DeviationPoints = 10;
input ulong MagicNumber = 20261205;

CTrade trade;
int fastHandle = INVALID_HANDLE;
int slowHandle = INVALID_HANDLE;
int atrHandle = INVALID_HANDLE;
datetime lastBar = 0;

bool DemoOrTester()
{
   return MQLInfoInteger(MQL_TESTER) != 0 ||
          AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_DEMO;
}

int OnInit()
{
   if(!DemoOrTester())
   {
      Print("DemoTrendEA requires a demo account or Strategy Tester.");
      return INIT_FAILED;
   }

   if(FastEMA < 1 || SlowEMA <= FastEMA || ATRPeriod < 1 ||
      ATRMultiplier <= 0 || RewardRisk <= 0 ||
      RiskPercent <= 0 || RiskPercent > 1 ||
      MaxSpreadPoints < 1 || DeviationPoints < 0 || MagicNumber == 0)
      return INIT_PARAMETERS_INCORRECT;

   fastHandle = iMA(_Symbol, SignalTimeframe, FastEMA, 0, MODE_EMA, PRICE_CLOSE);
   slowHandle = iMA(_Symbol, SignalTimeframe, SlowEMA, 0, MODE_EMA, PRICE_CLOSE);
   atrHandle = iATR(_Symbol, SignalTimeframe, ATRPeriod);
   if(fastHandle == INVALID_HANDLE || slowHandle == INVALID_HANDLE ||
      atrHandle == INVALID_HANDLE)
      return INIT_FAILED;

   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints((ulong)DeviationPoints);
   trade.SetAsyncMode(false);
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   if(fastHandle != INVALID_HANDLE) IndicatorRelease(fastHandle);
   if(slowHandle != INVALID_HANDLE) IndicatorRelease(slowHandle);
   if(atrHandle != INVALID_HANDLE) IndicatorRelease(atrHandle);
}

double CalculateVolume(const ENUM_ORDER_TYPE side, const double entry,
                       const double stop)
{
   const double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   const double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   const double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(minLot <= 0 || maxLot < minLot || step <= 0)
      return 0;

   double minLotPnL = 0;
   if(!OrderCalcProfit(side, _Symbol, minLot, entry, stop, minLotPnL) ||
      minLotPnL >= 0)
      return 0;

   const double budget = AccountInfoDouble(ACCOUNT_EQUITY) * RiskPercent / 100.0;
   const double cappedVolume = MathMin(maxLot, budget * minLot / -minLotPnL);
   if(cappedVolume < minLot)
      return 0;

   const double steps = MathFloor((cappedVolume - minLot) / step + 1e-9);
   const double volume = NormalizeDouble(minLot + steps * step, 8);

   double projectedPnL = 0;
   if(!OrderCalcProfit(side, _Symbol, volume, entry, stop, projectedPnL) ||
      projectedPnL >= 0 || -projectedPnL > budget)
      return 0;

   return volume;
}

void OnTick()
{
   if(!DemoOrTester())
      return;

   const datetime bar = iTime(_Symbol, SignalTimeframe, 0);
   if(bar == 0)
      return;
   if(lastBar == 0)
   {
      lastBar = bar;
      return;
   }
   if(bar == lastBar)
      return;

   double fast[2], slow[2], atr[1];
   if(CopyBuffer(fastHandle, 0, 1, 2, fast) != 2 ||
      CopyBuffer(slowHandle, 0, 1, 2, slow) != 2 ||
      CopyBuffer(atrHandle, 0, 1, 1, atr) != 1)
      return;

   lastBar = bar;

   // CopyBuffer puts the older closed bar at index 0.
   const bool buy = fast[0] <= slow[0] && fast[1] > slow[1];
   const bool sell = fast[0] >= slow[0] && fast[1] < slow[1];
   if((!buy && !sell) || atr[0] <= 0 || atr[0] == EMPTY_VALUE)
      return;

   if(PositionSelect(_Symbol))
      return;
   for(int index = OrdersTotal() - 1; index >= 0; --index)
   {
      if(OrderGetTicket(index) != 0 && OrderGetString(ORDER_SYMBOL) == _Symbol)
         return;
   }

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick) || tick.bid <= 0 || tick.ask < tick.bid)
      return;

   const double spread = tick.ask - tick.bid;
   if(spread > MaxSpreadPoints * _Point)
      return;

   const double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0)
      return;

   const double minStop =
      SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point + tickSize;
   const double distance = MathMax(atr[0] * ATRMultiplier, minStop + spread);
   const double entry = buy ? tick.ask : tick.bid;
   const double stop = NormalizeDouble(
      buy ? MathFloor((entry - distance) / tickSize) * tickSize
          : MathCeil((entry + distance) / tickSize) * tickSize, _Digits);

   const double targetDistance =
      MathMax(MathAbs(entry - stop) * RewardRisk, minStop);
   const double target = NormalizeDouble(
      buy ? MathCeil((entry + targetDistance) / tickSize) * tickSize
          : MathFloor((entry - targetDistance) / tickSize) * tickSize, _Digits);
   if(stop <= 0 || target <= 0)
      return;

   const ENUM_ORDER_TYPE side = buy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   const double volume = CalculateVolume(side, entry, stop);
   double margin = 0;
   if(volume <= 0 || !OrderCalcMargin(side, _Symbol, volume, entry, margin) ||
      margin > AccountInfoDouble(ACCOUNT_MARGIN_FREE) ||
      !trade.SetTypeFillingBySymbol(_Symbol))
      return;

   const bool sent = buy
      ? trade.Buy(volume, _Symbol, entry, stop, target, "DemoTrendEA")
      : trade.Sell(volume, _Symbol, entry, stop, target, "DemoTrendEA");

   PrintFormat("%s %.8f lots, sent=%d, retcode=%u (%s), order=%I64u, deal=%I64u",
               EnumToString(side), volume, (int)sent, trade.ResultRetcode(),
               trade.ResultRetcodeDescription(), trade.ResultOrder(), trade.ResultDeal());
}
