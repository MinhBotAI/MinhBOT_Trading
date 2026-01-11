//+------------------------------------------------------------------+
//| Exness XAU Trade Assistant + Execution Bot (Basket Shared SL/TP) |
//| v1.40: If ANY position hits SL -> close all remaining positions  |
//| Shared SL+TP follow master (#1). User can edit master anytime.   |
//| Move master SL to BE at 1R and sync to all.                      |
//| Candle countdown text right & below wick.                        |
//+------------------------------------------------------------------+
#property strict
#property version   "1.40"

#include <Trade/Trade.mqh>
CTrade trade;

//-------------------- Inputs --------------------
input double RiskPercent      = 1.5;      // Risk % of balance per order (based on used SL distance)
input int    SL_Pips          = 60;       // default SL if no master exists
input int    TP_Pips          = 120;      // default TP if no master exists
input long   MagicNumber      = 20260111; // Magic
input int    MaxPositions     = 0;        // 0=unlimited (hedging). Netting accounts: 1 position/symbol anyway.
input int    SlippagePoints   = 50;       // Max deviation in points

input bool   UseSharedSLTP    = true;     // All orders share SL+TP of master
input bool   SyncSharedSLTP   = true;     // Keep syncing SL+TP to master (lets user change anytime)
input bool   MoveToBEAt1R     = true;     // When master reaches 1R, move master SL to BE and sync
input bool   CloseAllIfAnySL  = true;     // If any position closed by SL -> close the rest immediately

input bool   ShowCandleTimer  = true;
input int    TimerFontSize    = 10;
input int    TimerOffsetPips  = 3;        // Below wick (LOW) by this many pips (smaller = closer)

//-------------------- UI --------------------
string BTN_BUY   = "TA_BUY";
string BTN_SELL  = "TA_SELL";
string BTN_CLOSE = "TA_CLOSEALL";
string OBJ_TIMER = "TA_CANDLE_TIMER";

//-------------------- internal guard --------------------
bool g_closing_all = false;

//+------------------------------------------------------------------+
//| Utilities                                                        |
//+------------------------------------------------------------------+
double PipSize()
{
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   if(digits == 3 || digits == 5) return 10.0 * point;
   return point;
}

double NormalizeVolume(double vol)
{
   double vmin = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double vmax = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double vstep= SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(vol < vmin) vol = vmin;
   if(vol > vmax) vol = vmax;

   double steps = MathFloor(vol / vstep);
   double v = steps * vstep;
   return NormalizeDouble(v, 2);
}

double CalcLotByRisk(double sl_distance_price)
{
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskMoney = balance * (RiskPercent / 100.0);

   double tick_value = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tick_size  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);

   if(tick_value <= 0 || tick_size <= 0 || sl_distance_price <= 0)
      return 0.0;

   double loss_per_lot = (sl_distance_price / tick_size) * tick_value;
   if(loss_per_lot <= 0) return 0.0;

   double lot = riskMoney / loss_per_lot;
   return NormalizeVolume(lot);
}

int CountPositionsByMagic()
{
   int cnt = 0;
   for(int i=PositionsTotal()-1; i>=0; i--)
   {
      if(!PositionSelectByIndex(i)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((long)PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
      cnt++;
   }
   return cnt;
}

// Modify SL/TP by ticket (hedging-safe)
bool ModifyPositionByTicket(ulong ticket, double newSL, double newTP)
{
   MqlTradeRequest req;
   MqlTradeResult  res;
   ZeroMemory(req);
   ZeroMemory(res);

   req.action   = TRADE_ACTION_SLTP;
   req.position = ticket;
   req.symbol   = _Symbol;
   req.sl       = newSL;
   req.tp       = newTP;
   req.magic    = MagicNumber;

   bool ok = OrderSend(req, res);
   if(!ok || (res.retcode != TRADE_RETCODE_DONE && res.retcode != TRADE_RETCODE_DONE_PARTIAL))
   {
      Print("ModifyPositionByTicket failed. retcode=", res.retcode, " comment=", res.comment);
      return false;
   }
   return true;
}

bool ClosePositionByTicket(ulong ticket)
{
   if(!PositionSelectByTicket(ticket)) return false;

   string sym = PositionGetString(POSITION_SYMBOL);
   long type  = (long)PositionGetInteger(POSITION_TYPE);
   double vol = PositionGetDouble(POSITION_VOLUME);

   double price = (type == POSITION_TYPE_BUY) ? SymbolInfoDouble(sym, SYMBOL_BID)
                                              : SymbolInfoDouble(sym, SYMBOL_ASK);

   MqlTradeRequest req;
   MqlTradeResult  res;
   ZeroMemory(req);
   ZeroMemory(res);

   req.action    = TRADE_ACTION_DEAL;
   req.position  = ticket;
   req.symbol    = sym;
   req.volume    = vol;
   req.magic     = MagicNumber;
   req.deviation = SlippagePoints;
   req.type      = (type == POSITION_TYPE_BUY) ? ORDER_TYPE_SELL : ORDER_TYPE_BUY;
   req.price     = price;

   bool ok = OrderSend(req, res);
   if(!ok || (res.retcode != TRADE_RETCODE_DONE && res.retcode != TRADE_RETCODE_DONE_PARTIAL))
   {
      Print("ClosePositionByTicket failed. retcode=", res.retcode, " comment=", res.comment);
      return false;
   }
   return true;
}

// Master = the earliest (oldest) position among ALL (BUY+SELL) for this EA+symbol
bool GetMasterBasket(ulong &masterTicket, double &masterEntry, double &masterSL, double &masterTP, long &masterType, datetime &masterTime)
{
   masterTicket = 0;
   masterEntry  = 0;
   masterSL     = 0;
   masterTP     = 0;
   masterType   = -1;
   masterTime   = 0;

   bool found = false;

   for(int i=PositionsTotal()-1; i>=0; i--)
   {
      if(!PositionSelectByIndex(i)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((long)PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

      datetime t = (datetime)PositionGetInteger(POSITION_TIME);
      ulong ticket = (ulong)PositionGetInteger(POSITION_TICKET);

      if(!found || t < masterTime)
      {
         found = true;
         masterTime   = t;
         masterTicket = ticket;
         masterEntry  = PositionGetDouble(POSITION_PRICE_OPEN);
         masterSL     = PositionGetDouble(POSITION_SL);
         masterTP     = PositionGetDouble(POSITION_TP);
         masterType   = (long)PositionGetInteger(POSITION_TYPE);
      }
   }
   return found;
}

// Sync ALL positions to master's SL+TP (both BUY+SELL)
void SyncAllToMasterSLTP()
{
   if(!UseSharedSLTP || !SyncSharedSLTP) return;

   ulong masterTicket;
   double masterEntry, masterSL, masterTP;
   long masterType;
   datetime masterTime;

   if(!GetMasterBasket(masterTicket, masterEntry, masterSL, masterTP, masterType, masterTime))
      return;

   if(masterSL <= 0 && masterTP <= 0) return;

   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double sl = masterSL > 0 ? NormalizeDouble(masterSL, digits) : 0.0;
   double tp = masterTP > 0 ? NormalizeDouble(masterTP, digits) : 0.0;

   for(int i=PositionsTotal()-1; i>=0; i--)
   {
      if(!PositionSelectByIndex(i)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((long)PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

      ulong ticket = (ulong)PositionGetInteger(POSITION_TICKET);
      if(ticket == masterTicket) continue;

      double curSL = PositionGetDouble(POSITION_SL);
      double curTP = PositionGetDouble(POSITION_TP);

      bool need = false;
      if(sl > 0 && MathAbs(curSL - sl) > (PipSize()*0.05)) need = true;
      if(tp > 0 && MathAbs(curTP - tp) > (PipSize()*0.05)) need = true;

      if(need)
         ModifyPositionByTicket(ticket, sl > 0 ? sl : curSL, tp > 0 ? tp : curTP);
   }
}

// Move MASTER SL to BE at 1R (based on master's entry & SL), then sync all
void MoveMasterToBEAt1R()
{
   if(!UseSharedSLTP || !MoveToBEAt1R) return;

   ulong masterTicket;
   double entry, sl, tp;
   long masterType;
   datetime masterTime;

   if(!GetMasterBasket(masterTicket, entry, sl, tp, masterType, masterTime))
      return;

   if(sl <= 0) return;

   double oneR = MathAbs(entry - sl);
   if(oneR <= 0) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   double move = (masterType == POSITION_TYPE_BUY) ? (bid - entry) : (entry - ask);

   // already BE?
   if(masterType == POSITION_TYPE_BUY && sl >= entry - (PipSize()*0.1)) return;
   if(masterType == POSITION_TYPE_SELL && sl <= entry + (PipSize()*0.1)) return;

   if(move >= oneR)
   {
      int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
      double beSL = NormalizeDouble(entry, digits);

      if(ModifyPositionByTicket(masterTicket, beSL, tp))
      {
         Print("Master moved to BE. ticket=", masterTicket, " SL=", beSL);
         SyncAllToMasterSLTP();
      }
   }
}

void CloseAllPositions()
{
   if(g_closing_all) return;
   g_closing_all = true;

   for(int i=PositionsTotal()-1; i>=0; i--)
   {
      if(!PositionSelectByIndex(i)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((long)PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

      ulong ticket = (ulong)PositionGetInteger(POSITION_TICKET);
      ClosePositionByTicket(ticket);
   }

   g_closing_all = false;
}

//+------------------------------------------------------------------+
//| Trading                                                          |
//+------------------------------------------------------------------+
bool PlaceMarketOrder(bool isBuy)
{
   if(MaxPositions > 0)
   {
      int cnt = CountPositionsByMagic();
      if(cnt >= MaxPositions)
      {
         Print("MaxPositions reached: ", MaxPositions);
         return false;
      }
   }

   double pip = PipSize();
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double price = isBuy ? ask : bid;

   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);

   double sl = 0, tp = 0;

   if(UseSharedSLTP)
   {
      ulong masterTicket;
      double masterEntry, masterSL, masterTP;
      long masterType;
      datetime masterTime;

      if(GetMasterBasket(masterTicket, masterEntry, masterSL, masterTP, masterType, masterTime))
      {
         if(masterSL > 0) sl = masterSL;
         if(masterTP > 0) tp = masterTP;
      }
   }

   if(sl <= 0)
   {
      double sl_dist = SL_Pips * pip;
      sl = isBuy ? (price - sl_dist) : (price + sl_dist);
   }
   if(tp <= 0)
   {
      double tp_dist = TP_Pips * pip;
      tp = isBuy ? (price + tp_dist) : (price - tp_dist);
   }

   sl = NormalizeDouble(sl, digits);
   tp = NormalizeDouble(tp, digits);

   double sl_distance_price = MathAbs(price - sl);
   double lot = CalcLotByRisk(sl_distance_price);
   if(lot <= 0)
   {
      Print("Lot calculation failed. Check symbol tick_value/tick_size.");
      return false;
   }

   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(SlippagePoints);

   bool ok = isBuy ? trade.Buy(lot, _Symbol, price, sl, tp, "TA Market BUY")
                   : trade.Sell(lot, _Symbol, price, sl, tp, "TA Market SELL");

   if(!ok)
   {
      Print("Order failed. retcode=", trade.ResultRetcode(), " ", trade.ResultRetcodeDescription());
      return false;
   }

   Print("Order placed: ", (isBuy ? "BUY" : "SELL"), " lot=", lot, " SL=", sl, " TP=", tp);

   SyncAllToMasterSLTP();
   return true;
}

//+------------------------------------------------------------------+
//| UI (Buttons)                                                     |
//+------------------------------------------------------------------+
void CreateButton(const string name, const string text, int x, int y, int w, int h)
{
   if(ObjectFind(0, name) >= 0) ObjectDelete(0, name);

   ObjectCreate(0, name, OBJ_BUTTON, 0, 0, 0);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, name, OBJPROP_YSIZE, h);
   ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 10);
   ObjectSetString (0, name, OBJPROP_TEXT, text);
   ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
}

//+------------------------------------------------------------------+
//| Candle Timer Text (right & below wick)                           |
//+------------------------------------------------------------------+
string TwoDigits(int v) { if(v < 10) return "0" + (string)v; return (string)v; }

void UpdateCandleTimer()
{
   if(!ShowCandleTimer) return;

   datetime barTime = iTime(_Symbol, _Period, 0);
   if(barTime <= 0) return;

   int periodSec = PeriodSeconds(_Period);
   datetime closeTime = barTime + periodSec;

   int remain = (int)(closeTime - TimeCurrent());
   if(remain < 0) remain = 0;

   int mm = remain / 60;
   int ss = remain % 60;

   string txt = "Close in " + (string)mm + ":" + TwoDigits(ss);

   double pip = PipSize();
   double y = iLow(_Symbol, _Period, 0) - (TimerOffsetPips * pip); // under wick
   datetime x = closeTime; // right side

   if(ObjectFind(0, OBJ_TIMER) < 0)
   {
      ObjectCreate(0, OBJ_TIMER, OBJ_TEXT, 0, x, y);
      ObjectSetInteger(0, OBJ_TIMER, OBJPROP_ANCHOR, ANCHOR_RIGHT);
      ObjectSetInteger(0, OBJ_TIMER, OBJPROP_FONTSIZE, TimerFontSize);
      ObjectSetInteger(0, OBJ_TIMER, OBJPROP_COLOR, clrWhite);
      ObjectSetInteger(0, OBJ_TIMER, OBJPROP_HIDDEN, true);
      ObjectSetInteger(0, OBJ_TIMER, OBJPROP_SELECTABLE, false);
   }
   else
   {
      ObjectMove(0, OBJ_TIMER, 0, x, y);
   }

   ObjectSetString(0, OBJ_TIMER, OBJPROP_TEXT, txt);
}

//+------------------------------------------------------------------+
//| MT5 Events                                                       |
//+------------------------------------------------------------------+
int OnInit()
{
   CreateButton(BTN_BUY,   "BUY",       10, 20,  70, 24);
   CreateButton(BTN_SELL,  "SELL",      90, 20,  70, 24);
   CreateButton(BTN_CLOSE, "CLOSE ALL", 170, 20, 90, 24);

   EventSetTimer(1);
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
   ObjectDelete(0, BTN_BUY);
   ObjectDelete(0, BTN_SELL);
   ObjectDelete(0, BTN_CLOSE);
   ObjectDelete(0, OBJ_TIMER);
   EventKillTimer();
}

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(id != CHARTEVENT_OBJECT_CLICK) return;

   if(sparam == BTN_BUY)        PlaceMarketOrder(true);
   else if(sparam == BTN_SELL)  PlaceMarketOrder(false);
   else if(sparam == BTN_CLOSE) CloseAllPositions();
}

void OnTimer()
{
   UpdateCandleTimer();
}

void OnTick()
{
   SyncAllToMasterSLTP();
   MoveMasterToBEAt1R();
}

// IMPORTANT: detect SL hit -> close all remaining
void OnTradeTransaction(const MqlTradeTransaction& trans,
                        const MqlTradeRequest& request,
                        const MqlTradeResult& result)
{
   if(!CloseAllIfAnySL) return;
   if(g_closing_all) return;

   // We care when a DEAL is added (a position close event creates a deal)
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD) return;
   if(trans.symbol != _Symbol) return;

   // Read deal info
   ulong deal = trans.deal;
   if(deal == 0) return;

   long deal_magic = (long)HistoryDealGetInteger(deal, DEAL_MAGIC);
   if(deal_magic != MagicNumber) return;

   long reason = (long)HistoryDealGetInteger(deal, DEAL_REASON);
   // If this deal happened because of Stop Loss -> close everything else
   if(reason == DEAL_REASON_SL)
   {
      Print("Detected SL hit on a deal. Closing all remaining positions...");
      CloseAllPositions();
   }
}
//+------------------------------------------------------------------+
