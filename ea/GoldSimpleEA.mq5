//+------------------------------------------------------------------+
//|                                                 GoldSimpleEA.mq5 |
//|  Simple short-term gold EA for MT5 (works on XAUUSD / XAUUSDc)    |
//|  - One position at a time, SL and TP on every order               |
//|  - Optional capped martingale (resets after a win or max steps)   |
//|  - Daily loss limit + max trades per day                          |
//|  - Entry: EMA trend + pullback to fast EMA + RSI filter           |
//|  - Trading hours filter + optional USD high-impact news filter    |
//|  No guarantee of profit. Test in Strategy Tester / Cent first.    |
//+------------------------------------------------------------------+
#property copyright "GoldSimpleEA"
#property version   "1.10"
#property description "Simple gold EA: EMA trend + pullback + RSI, fixed SL/TP, daily loss limit, optional capped martingale."

#include <Trade\Trade.mqh>

//--- Order settings
input group "=== Order ==="
input double InpBaseLot          = 0.01;   // Base lot
input double InpStopLossUSD      = 5.0;    // Stop Loss distance in price (USD), e.g. 5.0 = $5 move
input double InpTakeProfitUSD    = 7.5;    // Take Profit distance in price (USD)
input double InpMaxSpreadUSD     = 0.80;   // Max spread allowed (price, USD)
input ulong  InpMagic            = 20261217; // Magic number

//--- Martingale settings
input group "=== Martingale (capped) ==="
input bool   InpUseMartingale    = true;   // Use martingale after a loss
input double InpMartiMultiplier  = 2.0;    // Lot multiplier after each loss
input int    InpMartiMaxSteps    = 3;      // Max steps (3 = 0.01 -> 0.02 -> 0.04, then back to base)
input double InpMaxLot           = 0.04;   // Hard cap: lot never above this

//--- Signal settings
input group "=== Signal ==="
input ENUM_TIMEFRAMES InpTimeframe = PERIOD_M15; // Signal timeframe
input int    InpFastEMA          = 20;     // Fast EMA period
input int    InpSlowEMA          = 50;     // Slow EMA period
input int    InpRSIPeriod        = 14;     // RSI period
input double InpRSIBuyMin        = 50.0;   // Buy only if RSI >= this
input double InpRSIBuyMax        = 70.0;   // Buy only if RSI <= this
input double InpRSISellMin       = 30.0;   // Sell only if RSI >= this
input double InpRSISellMax       = 50.0;   // Sell only if RSI <= this

//--- Risk settings
input group "=== Daily risk ==="
input double InpMaxDailyLoss     = 200.0;  // Max loss per day (account currency; Cent: 200 USC = 2 USD)
input int    InpMaxTradesPerDay  = 5;      // Max new trades per day
input bool   InpCloseOnDailyLoss = true;   // Close open trade when daily loss limit is hit

//--- Time / news filters
input group "=== Time & News ==="
input int    InpStartHour        = 8;      // Start hour (server time, Exness = GMT+0)
input int    InpEndHour          = 20;     // End hour (server time); no new trades from this hour
input bool   InpNoFriday         = false;  // Do not open new trades on Friday
input bool   InpAvoidNews        = true;   // Avoid USD high-impact news (live only; not in tester)
input int    InpNewsMinsBefore   = 30;     // Minutes before news to stop
input int    InpNewsMinsAfter    = 30;     // Minutes after news to stop

//--- globals
CTrade   trade;
int      hFast = INVALID_HANDLE;
int      hSlow = INVALID_HANDLE;
int      hRSI  = INVALID_HANDLE;
datetime lastBarTime = 0;

//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpStopLossUSD <= 0 || InpTakeProfitUSD <= 0)
     {
      Print("SL and TP must be greater than 0");
      return(INIT_PARAMETERS_INCORRECT);
     }
   if(InpFastEMA >= InpSlowEMA)
     {
      Print("Fast EMA must be smaller than Slow EMA");
      return(INIT_PARAMETERS_INCORRECT);
     }

   hFast = iMA(_Symbol, InpTimeframe, InpFastEMA, 0, MODE_EMA, PRICE_CLOSE);
   hSlow = iMA(_Symbol, InpTimeframe, InpSlowEMA, 0, MODE_EMA, PRICE_CLOSE);
   hRSI  = iRSI(_Symbol, InpTimeframe, InpRSIPeriod, PRICE_CLOSE);
   if(hFast == INVALID_HANDLE || hSlow == INVALID_HANDLE || hRSI == INVALID_HANDLE)
     {
      Print("Failed to create indicators");
      return(INIT_FAILED);
     }

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(50);
   trade.SetTypeFillingBySymbol(_Symbol);
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(hFast != INVALID_HANDLE) IndicatorRelease(hFast);
   if(hSlow != INVALID_HANDLE) IndicatorRelease(hSlow);
   if(hRSI  != INVALID_HANDLE) IndicatorRelease(hRSI);
   Comment("");
  }

//+------------------------------------------------------------------+
//| Is there an open position of this EA on this symbol?             |
//+------------------------------------------------------------------+
bool HasOpenPosition(ulong &ticket)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong t = PositionGetTicket(i);
      if(t == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC) == InpMagic)
        {
         ticket = t;
         return(true);
        }
     }
   return(false);
  }

//+------------------------------------------------------------------+
datetime DayStart()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   t.hour = 0; t.min = 0; t.sec = 0;
   return(StructToTime(t));
  }

//+------------------------------------------------------------------+
//| Today's closed P/L and number of trades opened today             |
//+------------------------------------------------------------------+
void GetTodayStats(double &closedPL, int &tradesToday)
  {
   closedPL = 0.0;
   tradesToday = 0;
   if(!HistorySelect(DayStart(), TimeCurrent() + 3600))
      return;
   int total = HistoryDealsTotal();
   for(int i = 0; i < total; i++)
     {
      ulong d = HistoryDealGetTicket(i);
      if(d == 0) continue;
      if((ulong)HistoryDealGetInteger(d, DEAL_MAGIC) != InpMagic) continue;
      if(HistoryDealGetString(d, DEAL_SYMBOL) != _Symbol) continue;
      long entry = HistoryDealGetInteger(d, DEAL_ENTRY);
      if(entry == DEAL_ENTRY_IN)
         tradesToday++;
      closedPL += HistoryDealGetDouble(d, DEAL_PROFIT)
                + HistoryDealGetDouble(d, DEAL_SWAP)
                + HistoryDealGetDouble(d, DEAL_COMMISSION)
                + HistoryDealGetDouble(d, DEAL_FEE);
     }
  }

//+------------------------------------------------------------------+
//| Count consecutive losing trades (most recent first), all days     |
//+------------------------------------------------------------------+
int ConsecutiveLosses()
  {
   if(!HistorySelect(0, TimeCurrent() + 3600))
      return(0);
   int losses = 0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
     {
      ulong d = HistoryDealGetTicket(i);
      if(d == 0) continue;
      if((ulong)HistoryDealGetInteger(d, DEAL_MAGIC) != InpMagic) continue;
      if(HistoryDealGetString(d, DEAL_SYMBOL) != _Symbol) continue;
      long entry = HistoryDealGetInteger(d, DEAL_ENTRY);
      if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_INOUT) continue;
      double p = HistoryDealGetDouble(d, DEAL_PROFIT)
               + HistoryDealGetDouble(d, DEAL_SWAP)
               + HistoryDealGetDouble(d, DEAL_COMMISSION)
               + HistoryDealGetDouble(d, DEAL_FEE);
      if(p < 0) losses++;
      else break;            // a win (or break-even) resets the sequence
     }
   return(losses);
  }

//+------------------------------------------------------------------+
double NormalizeLot(double lot)
  {
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0) stepLot = 0.01;
   lot = MathFloor(lot / stepLot + 1e-9) * stepLot;
   if(lot < minLot) lot = minLot;
   if(lot > maxLot) lot = maxLot;
   return(NormalizeDouble(lot, 2));
  }

//+------------------------------------------------------------------+
//| Lot for the next trade (base lot, or capped martingale)          |
//+------------------------------------------------------------------+
double NextLot(int &step)
  {
   step = 0;
   double lot = InpBaseLot;
   if(InpUseMartingale && InpMartiMaxSteps > 0 && InpMartiMultiplier > 1.0)
     {
      int losses = ConsecutiveLosses();
      // after max steps, start again from base lot
      step = losses % (InpMartiMaxSteps);
      lot = InpBaseLot * MathPow(InpMartiMultiplier, step);
     }
   if(InpMaxLot > 0 && lot > InpMaxLot) lot = InpMaxLot;
   return(NormalizeLot(lot));
  }

//+------------------------------------------------------------------+
bool InTradingHours()
  {
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   if(InpNoFriday && t.day_of_week == 5) return(false);
   if(t.day_of_week == 0 || t.day_of_week == 6) return(false);
   if(InpStartHour <= InpEndHour)
      return(t.hour >= InpStartHour && t.hour < InpEndHour);
   // window passes midnight, e.g. 22 -> 3
   return(t.hour >= InpStartHour || t.hour < InpEndHour);
  }

//+------------------------------------------------------------------+
//| True if a USD high-impact event is near (live trading only)      |
//+------------------------------------------------------------------+
bool NewsBlocked()
  {
   if(!InpAvoidNews) return(false);
   if(MQLInfoInteger(MQL_TESTER)) return(false);   // calendar not available in tester
   datetime now  = TimeTradeServer();
   datetime from = now - InpNewsMinsAfter * 60;
   datetime to   = now + InpNewsMinsBefore * 60;
   MqlCalendarValue values[];
   int n = CalendarValueHistory(values, from, to, NULL, "USD");
   for(int i = 0; i < n; i++)
     {
      MqlCalendarEvent ev;
      if(CalendarEventById(values[i].event_id, ev) &&
         ev.importance == CALENDAR_IMPORTANCE_HIGH)
         return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Signal: +1 buy, -1 sell, 0 none (uses the last closed bar)        |
//+------------------------------------------------------------------+
int GetSignal()
  {
   double fast[], slow[], rsi[];
   MqlRates r[];
   ArraySetAsSeries(fast, true);
   ArraySetAsSeries(slow, true);
   ArraySetAsSeries(rsi, true);
   ArraySetAsSeries(r, true);
   if(CopyBuffer(hFast, 0, 0, 3, fast) < 3) return(0);
   if(CopyBuffer(hSlow, 0, 0, 3, slow) < 3) return(0);
   if(CopyBuffer(hRSI,  0, 0, 3, rsi)  < 3) return(0);
   if(CopyRates(_Symbol, InpTimeframe, 0, 3, r) < 3) return(0);

   // Bar 1 = last closed bar
   bool upTrend   = fast[1] > slow[1] && r[1].close > slow[1];
   bool downTrend = fast[1] < slow[1] && r[1].close < slow[1];

   // Buy: up trend, bar dipped to fast EMA and closed back above it, RSI in range
   if(upTrend && r[1].low <= fast[1] && r[1].close > fast[1] &&
      rsi[1] >= InpRSIBuyMin && rsi[1] <= InpRSIBuyMax)
      return(1);

   // Sell: down trend, bar rose to fast EMA and closed back below it, RSI in range
   if(downTrend && r[1].high >= fast[1] && r[1].close < fast[1] &&
      rsi[1] >= InpRSISellMin && rsi[1] <= InpRSISellMax)
      return(-1);

   return(0);
  }

//+------------------------------------------------------------------+
bool OpenTrade(int dir, double lot)
  {
   int    digits   = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double point    = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double minStop  = (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * point;
   double slDist   = MathMax(InpStopLossUSD, minStop + 2 * point);
   double tpDist   = MathMax(InpTakeProfitUSD, minStop + 2 * point);

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return(false);

   ENUM_ORDER_TYPE type = (dir > 0) ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   double price = (dir > 0) ? tick.ask : tick.bid;
   double sl    = (dir > 0) ? price - slDist : price + slDist;
   double tp    = (dir > 0) ? price + tpDist : price - tpDist;
   sl = NormalizeDouble(sl, digits);
   tp = NormalizeDouble(tp, digits);

   // margin check
   double margin = 0.0;
   if(!OrderCalcMargin(type, _Symbol, lot, price, margin) ||
      margin > AccountInfoDouble(ACCOUNT_MARGIN_FREE))
     {
      Print("Not enough free margin for lot ", DoubleToString(lot, 2));
      return(false);
     }

   bool ok = (dir > 0) ? trade.Buy(lot, _Symbol, price, sl, tp, "GoldSimpleEA")
                       : trade.Sell(lot, _Symbol, price, sl, tp, "GoldSimpleEA");
   if(!ok || (trade.ResultRetcode() != TRADE_RETCODE_DONE &&
              trade.ResultRetcode() != TRADE_RETCODE_PLACED))
     {
      Print("Order failed: ", trade.ResultRetcode(), " ", trade.ResultRetcodeDescription());
      return(false);
     }
   Print((dir > 0 ? "BUY " : "SELL "), DoubleToString(lot, 2), " @ ", DoubleToString(price, digits),
         " SL ", DoubleToString(sl, digits), " TP ", DoubleToString(tp, digits));
   return(true);
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   double closedPL; int tradesToday;
   GetTodayStats(closedPL, tradesToday);

   ulong posTicket = 0;
   bool  hasPos = HasOpenPosition(posTicket);
   double floating = 0.0;
   if(hasPos && PositionSelectByTicket(posTicket))
      floating = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);

   double todayPL = closedPL + floating;
   bool lossHit = (InpMaxDailyLoss > 0 && todayPL <= -InpMaxDailyLoss);

   // Daily loss limit: close open trade and stop for the day
   if(lossHit && hasPos && InpCloseOnDailyLoss)
     {
      if(trade.PositionClose(posTicket))
        {
         Print("Daily loss limit hit, position closed");
         hasPos = false;
        }
     }

   int step = 0;
   double nextLot = NextLot(step);
   string status = "Waiting for signal";
   if(lossHit)                                   status = "STOP: daily loss limit hit";
   else if(tradesToday >= InpMaxTradesPerDay)    status = "STOP: max trades today";
   else if(hasPos)                               status = "In a trade";
   else if(!InTradingHours())                    status = "Outside trading hours";
   else if(NewsBlocked())                        status = "News time - paused";

   double spread = SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID);
   Comment("GoldSimpleEA  ", _Symbol, "\n",
           "Today P/L: ", DoubleToString(todayPL, 2), " ", AccountInfoString(ACCOUNT_CURRENCY),
           "  (limit -", DoubleToString(InpMaxDailyLoss, 2), ")\n",
           "Trades today: ", tradesToday, " / ", InpMaxTradesPerDay, "\n",
           "Next lot: ", DoubleToString(nextLot, 2),
           (InpUseMartingale ? "  (martingale step " + IntegerToString(step) + ")" : ""), "\n",
           "Spread: ", DoubleToString(spread, 2), "\n",
           "Status: ", status);

   if(status != "Waiting for signal")
      return;

   // Only check once per new bar of the signal timeframe
   datetime barTime = iTime(_Symbol, InpTimeframe, 0);
   if(barTime == 0 || barTime == lastBarTime)
      return;
   lastBarTime = barTime;

   if(spread > InpMaxSpreadUSD)
     {
      Print("Spread too high: ", DoubleToString(spread, 2));
      return;
     }

   int sig = GetSignal();
   if(sig != 0)
      OpenTrade(sig, nextLot);
  }
//+------------------------------------------------------------------+
