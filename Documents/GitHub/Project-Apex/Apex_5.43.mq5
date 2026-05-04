//+------------------------------------------------------------------+
//|                                               Project_Apex.mq5   |
//|                                               V5.42: Alpha Striker|
//|                                                                  |
//|                                                                  |
//|           DEPLOY:                                                |
//|           Instance 1 — EURUSD M15, SwingMode=false, Magic=123456 |
//|           Instance 2 — EURUSD H4,  SwingMode=true,  Magic=789012 |
//+------------------------------------------------------------------+
#property copyright "Developed by Browdy"
#property version   "5.42"
#property strict

#include <Trade\Trade.mqh>

const string TRADE_COMMENT = "APEX Alpha Strike";

//=== 1. MODE =======================================================
input bool            SwingMode              = false;

//=== 2. RISK & GROWTH ==============================================
input double          RiskPercent            = 1.0;
input double          BaseLotSize            = 0.01;
input bool            UseCompounding         = true;
input ulong           MagicNumber            = 123456;

//=== 3. SPREAD (split by instrument type) ==========================
input int             ForexMaxSpread         = 30;    // pips  — EURUSD, AUDUSD etc.
input int             IndexMaxSpread         = 400;   // points — US30, USTEC, DE30

//=== 4. WATCHLIST ==================================================
input string          SymbolsToTrade         = "US30m,USTECm,DE30m,EURUSDm,AUDUSDm,USDCHFm,USDJPYm,NZDUSDm";

//=== 5. M15 INTRADAY PARAMS ========================================
input double          M15_FalconImpulse      = 0.8;
input double          M15_VelocityTrigger    = 2.5;
input double          M15_ATR_Multiplier     = 3.0;
input int             M15_FastEMA            = 10;
input int             M15_SlowEMA            = 50;
input int             M15_MilkerBars         = 50;
input ENUM_TIMEFRAMES M15_HTF_Trend          = PERIOD_H1;
input int             M15_MaxPositions       = 3;
input int             M15_MinViperScore      = 4;

//=== 6. H4 SWING PARAMS ============================================
input double          H4_FalconImpulse       = 0.6;
input double          H4_VelocityTrigger     = 2.0;
input double          H4_ATR_Multiplier      = 4.0;
input int             H4_FastEMA             = 21;
input int             H4_SlowEMA             = 100;
input int             H4_MilkerBars          = 100;
input ENUM_TIMEFRAMES H4_HTF_Trend           = PERIOD_D1;
input int             H4_MaxPositions        = 2;
input int             H4_MinViperScore       = 4;

//=== 7. SHARED FILTERS =============================================
input double          RSI_OB_Level           = 70.0;
input double          RSI_OS_Level           = 30.0;
input int             OperandiLookback       = 10;

//=== 8. ADX FILTER =================================================
input int             ADX_Period             = 14;
input double          ADX_MinLevel           = 20.0;

//=== 9. VOLATILITY STATE ===========================================
input int             VolatilityLookback     = 20;
input double          VolLow_Threshold       = 0.50;
input double          VolHigh_Threshold      = 1.50;

//=== 10. SESSION FILTER ============================================
input bool            UseSessionFilter       = true;
input int             IndexSession_StartHour = 13;
input int             IndexSession_EndHour   = 20;
input int             ForexSession_StartHour = 7;
input int             ForexSession_EndHour   = 17;

//=== 11. NEWS BLOCKER ==============================================
input bool            UseNewsBlocker         = true;
input string          NewsTimesUTC           = "13:30,14:00,15:00";
input int             NewsBlockMinutes       = 30;

//=== 12. PARTIAL CLOSE =============================================
input bool            UsePartialClose        = true;
input double          PartialClosePercent    = 50.0;
input double          TP1_RR_Ratio           = 1.0;

//=== 13. CORRELATION GROUPS ========================================
input string          CorrelationGroupA      = "US30m,USTECm,DE30m";
input string          CorrelationGroupB      = "EURUSDm,AUDUSDm,NZDUSDm,USDCHFm,USDJPYm";

//=== 14. MINIMUM R:R ===============================================
input double          MinRRRatio             = 1.5;   // Skip trade if TP/SL < this

//=== 15. CONSECUTIVE LOSS PAUSE ====================================
input int             MaxConsecutiveLosses   = 3;     // Pause entries after N losses in a row
input bool            UseConsecutiveLossPause= true;

//=== 16. DAILY TRADE LIMIT =========================================
input int             MaxDailyTrades         = 4;     // Per instance, resets at midnight
input bool            UseDailyTradeLimit     = true;

//=== RUNTIME VARS ==================================================
double          ActiveFalconImpulse, ActiveVelocityTrigger, ActiveATR_Multiplier;
int             ActiveFastEMA, ActiveSlowEMA, ActiveMilkerBars;
ENUM_TIMEFRAMES ActiveHTF, ActivePeriod;
int             ActiveMaxPositions, ActiveMinViperScore;

CTrade trade;

struct SymbolData {
   string sym;
   int    hFast, hSlow, hRsi, hAtr, hAdx;
   double cachedFMa[2], cachedSMa[2], cachedRsi[2], cachedAtr[1], cachedAdx[1];
   bool   dataValid;
};

SymbolData watchData[];
int        totalSymbols  = 0;

// Partial close tracking — per ticket to survive multiple trades on same symbol
struct PartialCloseRecord { ulong ticket; bool done; };
PartialCloseRecord partialRecords[];
int                partialCount = 0;

// Correlation groups
string groupA[], groupB[];
int    groupACount = 0, groupBCount = 0;

// State trackers
int      consecutiveLosses = 0;
bool     tradingPaused     = false;
datetime pauseResetTime    = 0;
datetime lastBarTime       = 0;     // New bar gate
datetime lastRunTime       = 0;     // Double-fire guard

//+------------------------------------------------------------------+
//| HELPERS: Partial close record management                         |
//+------------------------------------------------------------------+
bool IsPartialDone(ulong ticket)
{
   for(int i=0;i<partialCount;i++)
      if(partialRecords[i].ticket==ticket) return partialRecords[i].done;
   return false;
}

void SetPartialDone(ulong ticket)
{
   for(int i=0;i<partialCount;i++) {
      if(partialRecords[i].ticket==ticket){ partialRecords[i].done=true; return; }
   }
   // New record
   ArrayResize(partialRecords, partialCount+1);
   partialRecords[partialCount].ticket = ticket;
   partialRecords[partialCount].done   = true;
   partialCount++;
}

void PrunePartialRecords()
{
   // Remove records for tickets no longer open — keeps array lean
   PartialCloseRecord temp[];
   int newCount=0;
   for(int i=0;i<partialCount;i++) {
      if(PositionSelectByTicket(partialRecords[i].ticket)) {
         ArrayResize(temp, newCount+1);
         temp[newCount++] = partialRecords[i];
      }
   }
   ArrayResize(partialRecords, newCount);
   ArrayCopy(partialRecords, temp);
   partialCount = newCount;
}

//+------------------------------------------------------------------+
//| INIT                                                             |
//+------------------------------------------------------------------+
int OnInit()
{
   trade.SetExpertMagicNumber(MagicNumber);

   if(!SwingMode) {
      ActiveFalconImpulse=M15_FalconImpulse; ActiveVelocityTrigger=M15_VelocityTrigger;
      ActiveATR_Multiplier=M15_ATR_Multiplier; ActiveFastEMA=M15_FastEMA;
      ActiveSlowEMA=M15_SlowEMA; ActiveMilkerBars=M15_MilkerBars;
      ActiveHTF=M15_HTF_Trend; ActiveMaxPositions=M15_MaxPositions;
      ActiveMinViperScore=M15_MinViperScore; ActivePeriod=PERIOD_M15;
      Print("APEX 5.4 — INTRADAY (M15) | Magic: ", MagicNumber);
   } else {
      ActiveFalconImpulse=H4_FalconImpulse; ActiveVelocityTrigger=H4_VelocityTrigger;
      ActiveATR_Multiplier=H4_ATR_Multiplier; ActiveFastEMA=H4_FastEMA;
      ActiveSlowEMA=H4_SlowEMA; ActiveMilkerBars=H4_MilkerBars;
      ActiveHTF=H4_HTF_Trend; ActiveMaxPositions=H4_MaxPositions;
      ActiveMinViperScore=H4_MinViperScore; ActivePeriod=PERIOD_H4;
      Print("APEX 5.4 — SWING (H4) | Magic: ", MagicNumber);
   }

   ushort sep=StringGetCharacter(",",0);
   StringSplit(CorrelationGroupA,sep,groupA); groupACount=ArraySize(groupA);
   StringSplit(CorrelationGroupB,sep,groupB); groupBCount=ArraySize(groupB);
   for(int i=0;i<groupACount;i++){StringTrimLeft(groupA[i]);StringTrimRight(groupA[i]);}
   for(int i=0;i<groupBCount;i++){StringTrimLeft(groupB[i]);StringTrimRight(groupB[i]);}

   string symArray[];
   StringSplit(SymbolsToTrade,sep,symArray);
   int rawCount=ArraySize(symArray);
   ArrayResize(watchData,rawCount);
   totalSymbols=0;

   for(int i=0;i<rawCount;i++) {
      string s=symArray[i];
      StringTrimLeft(s); StringTrimRight(s);
      if(s=="") continue;

      // Verify symbol exists on this broker before trying to load indicators
      if(!SymbolSelect(s,true) || SymbolInfoDouble(s,SYMBOL_BID)==0) {
         Print("APEX: Symbol not found on broker — skipping: '",s,
               "' | Check Market Watch for the exact name your broker uses.");
         continue;
      }

      // Give MT5 a moment to initialise data for newly selected symbols
      Sleep(200);

      SymbolData sd;
      sd.sym=s; sd.dataValid=false;
      sd.hFast = iMA(s,ActivePeriod,ActiveFastEMA,0,MODE_EMA,PRICE_CLOSE);
      sd.hSlow = iMA(s,ActivePeriod,ActiveSlowEMA,0,MODE_EMA,PRICE_CLOSE);
      sd.hRsi  = iRSI(s,ActivePeriod,14,PRICE_CLOSE);
      sd.hAtr  = iATR(s,ActivePeriod,14);
      sd.hAdx  = iADX(s,ActivePeriod,ADX_Period);

      if(sd.hFast==INVALID_HANDLE||sd.hSlow==INVALID_HANDLE||
         sd.hRsi==INVALID_HANDLE ||sd.hAtr==INVALID_HANDLE||sd.hAdx==INVALID_HANDLE) {
         Print("APEX: Indicator handle failed for '",s,"' — skipping.");
         // Release any handles that did load
         if(sd.hFast!=INVALID_HANDLE) IndicatorRelease(sd.hFast);
         if(sd.hSlow!=INVALID_HANDLE) IndicatorRelease(sd.hSlow);
         if(sd.hRsi !=INVALID_HANDLE) IndicatorRelease(sd.hRsi);
         if(sd.hAtr !=INVALID_HANDLE) IndicatorRelease(sd.hAtr);
         if(sd.hAdx !=INVALID_HANDLE) IndicatorRelease(sd.hAdx);
         continue;
      }

      watchData[totalSymbols]=sd;
      totalSymbols++;
      Print("APEX: Loaded '",s,"' successfully.");
   }
   ArrayResize(watchData,totalSymbols);

   if(totalSymbols==0) {
      Print("APEX: No valid symbols loaded. Check SymbolsToTrade names match your broker exactly.");
      return(INIT_FAILED);
   }

   EventSetTimer(1);
   Print("APEX 5.4 loaded ",totalSymbols," targets | ",EnumToString(ActivePeriod),
         " | MaxPos:",ActiveMaxPositions," | MaxDaily:",MaxDailyTrades);
   return(INIT_SUCCEEDED);
}

//+------------------------------------------------------------------+
//| DEINIT                                                           |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   EventKillTimer();
   for(int i=0;i<totalSymbols;i++){
      IndicatorRelease(watchData[i].hFast); IndicatorRelease(watchData[i].hSlow);
      IndicatorRelease(watchData[i].hRsi);  IndicatorRelease(watchData[i].hAtr);
      IndicatorRelease(watchData[i].hAdx);
   }
}

//+------------------------------------------------------------------+
//| TICK & TIMER                                                     |
//+------------------------------------------------------------------+
void OnTick()  { RunLogic(); }
void OnTimer() { RunLogic(); }

//+------------------------------------------------------------------+
//| TRADE TRANSACTION — track consecutive losses                     |
//+------------------------------------------------------------------+
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult  &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD) return;
   if(!HistoryDealSelect(trans.deal)) return;
   if(HistoryDealGetInteger(trans.deal,DEAL_MAGIC)!=(long)MagicNumber) return;
   if(HistoryDealGetInteger(trans.deal,DEAL_ENTRY)!=DEAL_ENTRY_OUT) return;

   double profit=HistoryDealGetDouble(trans.deal,DEAL_PROFIT);
   if(UseConsecutiveLossPause) {
      if(profit<0) {
         consecutiveLosses++;
         if(consecutiveLosses>=MaxConsecutiveLosses) {
            tradingPaused=true;
            // Pause resets at next midnight
            MqlDateTime d; TimeToStruct(TimeCurrent(),d);
            d.hour=23; d.min=59; d.sec=59;
            pauseResetTime=StructToTime(d)+1;
            Print("APEX: ",MaxConsecutiveLosses," consecutive losses — entries paused until midnight.");
         }
      } else {
         consecutiveLosses=0; // Reset streak on any win
      }
   }
}

//+------------------------------------------------------------------+
//| MAIN LOGIC                                                       |
//+------------------------------------------------------------------+
void RunLogic()
{
   // FIX: 1-second execution guard — prevents OnTick+OnTimer double-firing
   datetime now=TimeCurrent();
   if(now==lastRunTime) return;
   lastRunTime=now;

   // Reset pause at midnight
   if(tradingPaused && now>=pauseResetTime) {
      tradingPaused=false; consecutiveLosses=0;
      Print("APEX: Midnight reset — trading resumed.");
   }

   // Prune stale partial close records
   PrunePartialRecords();

   // Always manage open positions regardless of pause/limits
   ManageOpenPositions();

   // Gate 1: paused after consecutive losses
   if(tradingPaused) return;

   // Gate 2: position count
   if(CountOpenByMagic()>=ActiveMaxPositions) return;

   // Gate 3: daily trade limit
   if(UseDailyTradeLimit && GetTodayTradeCount()>=MaxDailyTrades) return;

   // Gate 4: news blocker
   if(UseNewsBlocker && IsNewsTime()) return;

   // Gate 5: new bar confirmation — only scan entries on a freshly closed candle
   datetime currentBar=iTime(_Symbol,ActivePeriod,1);
   if(currentBar==lastBarTime) return;
   lastBarTime=currentBar;

   // Ranking engine
   int bestIdx=-1, bestScore=-1;
   for(int i=0;i<totalSymbols;i++) {
      if(UseSessionFilter && !IsSessionActive(watchData[i].sym)) continue;
      if(!CheckSpread(watchData[i].sym)) continue;
      int score=CalculateViperScore(i);
      if(score>bestScore){ bestScore=score; bestIdx=i; }
   }

   if(bestIdx!=-1 && bestScore>=ActiveMinViperScore)
      ExecuteAlphaTrade(bestIdx);
}

//+------------------------------------------------------------------+
//| COUNT OPEN POSITIONS BY MAGIC                                    |
//+------------------------------------------------------------------+
int CountOpenByMagic()
{
   int count=0;
   for(int i=0;i<PositionsTotal();i++){
      ulong t=PositionGetTicket(i);
      if(t>0 && PositionGetInteger(POSITION_MAGIC)==(long)MagicNumber) count++;
   }
   return count;
}

//+------------------------------------------------------------------+
//| DAILY TRADE COUNT                                                |
//+------------------------------------------------------------------+
int GetTodayTradeCount()
{
   MqlDateTime d; TimeToStruct(TimeCurrent(),d);
   d.hour=0; d.min=0; d.sec=0;
   datetime dayStart=StructToTime(d);
   HistorySelect(dayStart,TimeCurrent());
   int count=0;
   for(int i=HistoryDealsTotal()-1;i>=0;i--){
      ulong deal=HistoryDealGetTicket(i);
      if(HistoryDealGetInteger(deal,DEAL_MAGIC)!=(long)MagicNumber) continue;
      if(HistoryDealGetInteger(deal,DEAL_ENTRY)!=DEAL_ENTRY_IN) continue;
      count++;
   }
   return count;
}

//+------------------------------------------------------------------+
//| SPREAD CHECK (per instrument type)                               |
//+------------------------------------------------------------------+
bool CheckSpread(string sym)
{
   long spread=(long)SymbolInfoInteger(sym,SYMBOL_SPREAD);
   bool isIndex=false;
   for(int i=0;i<groupACount;i++) if(sym==groupA[i]){isIndex=true;break;}
   return isIndex ? (spread<=IndexMaxSpread) : (spread<=ForexMaxSpread);
}

//+------------------------------------------------------------------+
//| CORRELATION GUARD                                                |
//+------------------------------------------------------------------+
bool IsCorrelationBlocked(string sym)
{
   int targetGroup=0;
   for(int i=0;i<groupACount;i++) if(sym==groupA[i]){targetGroup=1;break;}
   if(targetGroup==0)
      for(int i=0;i<groupBCount;i++) if(sym==groupB[i]){targetGroup=2;break;}
   if(targetGroup==0) return false;

   for(int i=0;i<PositionsTotal();i++){
      ulong ticket=PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=(long)MagicNumber) continue;
      string ps=PositionGetString(POSITION_SYMBOL);
      bool same=false;
      if(targetGroup==1) for(int j=0;j<groupACount;j++) if(ps==groupA[j]){same=true;break;}
      if(targetGroup==2) for(int j=0;j<groupBCount;j++) if(ps==groupB[j]){same=true;break;}
      if(same) return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| SESSION FILTER                                                   |
//+------------------------------------------------------------------+
bool IsSessionActive(string sym)
{
   MqlDateTime t; TimeToStruct(TimeGMT(),t);
   int h=t.hour;
   bool isIndex=false;
   for(int i=0;i<groupACount;i++) if(sym==groupA[i]){isIndex=true;break;}
   return isIndex
          ?(h>=IndexSession_StartHour && h<IndexSession_EndHour)
          :(h>=ForexSession_StartHour && h<ForexSession_EndHour);
}

//+------------------------------------------------------------------+
//| NEWS BLOCKER                                                     |
//+------------------------------------------------------------------+
bool IsNewsTime()
{
   MqlDateTime now; TimeToStruct(TimeGMT(),now);
   int nowMins=now.hour*60+now.min;
   string times[]; ushort sep=StringGetCharacter(",",0);
   StringSplit(NewsTimesUTC,sep,times);
   for(int i=0;i<ArraySize(times);i++){
      string t=times[i]; StringTrimLeft(t); StringTrimRight(t);
      string p[]; StringSplit(t,StringGetCharacter(":",0),p);
      if(ArraySize(p)<2) continue;
      int nm=(int)StringToInteger(p[0])*60+(int)StringToInteger(p[1]);
      if(MathAbs(nowMins-nm)<=NewsBlockMinutes) return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| VOLATILITY STATE                                                 |
//+------------------------------------------------------------------+
bool IsVolatilityNormal(int idx)
{
   double cur=watchData[idx].cachedAtr[0];
   if(cur<=0) return false;
   double buf[]; ArraySetAsSeries(buf,true);
   if(CopyBuffer(watchData[idx].hAtr,0,0,VolatilityLookback,buf)<VolatilityLookback) return true;
   double sum=0; for(int i=0;i<VolatilityLookback;i++) sum+=buf[i];
   double avg=sum/VolatilityLookback;
   if(avg<=0) return true;
   double ratio=cur/avg;
   return (ratio>=VolLow_Threshold && ratio<=VolHigh_Threshold);
}

//+------------------------------------------------------------------+
//| CANDLE PATTERN                                                   |
//+------------------------------------------------------------------+
bool HasCandlePattern(string sym, bool bullish)
{
   double o1=iOpen(sym,ActivePeriod,1), c1=iClose(sym,ActivePeriod,1);
   double h1=iHigh(sym,ActivePeriod,1), l1=iLow(sym,ActivePeriod,1);
   double o2=iOpen(sym,ActivePeriod,2), c2=iClose(sym,ActivePeriod,2);
   double body1=MathAbs(c1-o1), range1=h1-l1;
   if(range1<=0) return false;
   double wickRatio=body1/range1;
   bool pin=false;
   if(bullish){ double lw=MathMin(o1,c1)-l1; pin=(wickRatio<0.35&&lw>(range1*0.55)&&c1>o1); }
   else       { double uw=h1-MathMax(o1,c1); pin=(wickRatio<0.35&&uw>(range1*0.55)&&c1<o1); }
   bool eng=bullish?(c1>o1&&c2<o2&&c1>=o2&&o1<=c2):(c1<o1&&c2>o2&&c1<=o2&&o1>=c2);
   return (pin||eng);
}

//+------------------------------------------------------------------+
//| RSI DIVERGENCE                                                   |
//+------------------------------------------------------------------+
bool HasRSIDivergence(string sym, int idx, bool bullish)
{
   double rN[],rP[]; ArraySetAsSeries(rN,true); ArraySetAsSeries(rP,true);
   if(CopyBuffer(watchData[idx].hRsi,0,1,1,rN)<1) return false;
   if(CopyBuffer(watchData[idx].hRsi,0,6,1,rP)<1) return false;
   if(bullish){
      return (iLow(sym,ActivePeriod,1)<iLow(sym,ActivePeriod,6) && rN[0]>rP[0]);
   } else {
      return (iHigh(sym,ActivePeriod,1)>iHigh(sym,ActivePeriod,6) && rN[0]<rP[0]);
   }
}

//+------------------------------------------------------------------+
//| VIPER SCORE                                                      |
//+------------------------------------------------------------------+
int CalculateViperScore(int idx)
{
   watchData[idx].dataValid=false;
   string sym=watchData[idx].sym;
   double fMa[],sMa[],rsi[],atr[],adx[];
   ArraySetAsSeries(fMa,true); ArraySetAsSeries(sMa,true);
   ArraySetAsSeries(rsi,true); ArraySetAsSeries(atr,true);
   ArraySetAsSeries(adx,true);

   if(CopyBuffer(watchData[idx].hFast,0,0,2,fMa)<2||
      CopyBuffer(watchData[idx].hSlow,0,0,2,sMa)<2||
      CopyBuffer(watchData[idx].hRsi, 0,0,2,rsi)<2||
      CopyBuffer(watchData[idx].hAtr, 0,0,1,atr)<1||
      CopyBuffer(watchData[idx].hAdx, 0,0,1,adx)<1) return 0;

   watchData[idx].cachedFMa[0]=fMa[0]; watchData[idx].cachedFMa[1]=fMa[1];
   watchData[idx].cachedSMa[0]=sMa[0]; watchData[idx].cachedSMa[1]=sMa[1];
   watchData[idx].cachedRsi[0]=rsi[0]; watchData[idx].cachedRsi[1]=rsi[1];
   watchData[idx].cachedAtr[0]=atr[0];
   watchData[idx].cachedAdx[0]=adx[0];
   watchData[idx].dataValid=true;

   if(adx[0]<ADX_MinLevel) return 0;
   if(!IsVolatilityNormal(idx)) return 0;

   int score=0;
   bool bull=(fMa[0]>sMa[0]), bear=(fMa[0]<sMa[0]);
   double htfO=iOpen(sym,ActiveHTF,1), htfC=iClose(sym,ActiveHTF,1);

   if((bull&&htfC>htfO)||(bear&&htfC<htfO)) score++;
   if((bull&&rsi[0]>55)||(bear&&rsi[0]<45)) score++;
   double body=MathAbs(iOpen(sym,ActivePeriod,1)-iClose(sym,ActivePeriod,1));
   if(body>(atr[0]*ActiveFalconImpulse)) score++;
   if(CheckLiquiditySweep(sym)!=0) score++;
   if((bull&&rsi[0]<RSI_OB_Level)||(bear&&rsi[0]>RSI_OS_Level)) score++;
   if(HasCandlePattern(sym,bull)) score++;
   if(HasRSIDivergence(sym,idx,bull)) score++;

   return score;
}

//+------------------------------------------------------------------+
//| LIQUIDITY SWEEP                                                  |
//+------------------------------------------------------------------+
int CheckLiquiditySweep(string sym)
{
   double h=iHigh(sym,ActivePeriod,iHighest(sym,ActivePeriod,MODE_HIGH,OperandiLookback,2));
   double l=iLow(sym, ActivePeriod,iLowest(sym, ActivePeriod,MODE_LOW, OperandiLookback,2));
   if(iHigh(sym,ActivePeriod,1)>h&&iClose(sym,ActivePeriod,1)<h) return -1;
   if(iLow(sym, ActivePeriod,1)<l&&iClose(sym,ActivePeriod,1)>l) return  1;
   return 0;
}

//+------------------------------------------------------------------+
//| MILKERS ZONE                                                     |
//+------------------------------------------------------------------+
double GetMilkersZone(string sym, int dir)
{
   int bar=(dir==1)?iHighest(sym,ActivePeriod,MODE_HIGH,ActiveMilkerBars,1)
                   :iLowest(sym, ActivePeriod,MODE_LOW, ActiveMilkerBars,1);
   return (dir==1)?iHigh(sym,ActivePeriod,bar):iLow(sym,ActivePeriod,bar);
}

//+------------------------------------------------------------------+
//| APOLLO LOT SIZE                                                  |
//+------------------------------------------------------------------+
double CalculateApolloLot(string sym, double slDist)
{
   if(!UseCompounding) return BaseLotSize;
   if(slDist<=0) return BaseLotSize;
   double bal=AccountInfoDouble(ACCOUNT_BALANCE);
   double risk=bal*(RiskPercent/100.0);
   double tv=SymbolInfoDouble(sym,SYMBOL_TRADE_TICK_VALUE);
   double ts=SymbolInfoDouble(sym,SYMBOL_TRADE_TICK_SIZE);
   if(tv==0||ts==0) return BaseLotSize;
   double lot=risk/(slDist/ts*tv);
   double mn=SymbolInfoDouble(sym,SYMBOL_VOLUME_MIN);
   double mx=SymbolInfoDouble(sym,SYMBOL_VOLUME_MAX);
   double st=SymbolInfoDouble(sym,SYMBOL_VOLUME_STEP);
   lot=MathFloor(lot/st)*st;
   return NormalizeDouble(MathMax(mn,MathMin(mx,lot)),2);
}

//+------------------------------------------------------------------+
//| EXECUTE ALPHA TRADE                                              |
//+------------------------------------------------------------------+
void ExecuteAlphaTrade(int idx)
{
   if(!watchData[idx].dataValid) return;
   if(IsCorrelationBlocked(watchData[idx].sym)){
      Print("APEX: Correlation block — ",watchData[idx].sym); return;
   }

   string sym=watchData[idx].sym;
   double atrVal=watchData[idx].cachedAtr[0];
   double body=MathAbs(iOpen(sym,ActivePeriod,1)-iClose(sym,ActivePeriod,1));
   if(!(body>(atrVal*ActiveVelocityTrigger)||body>(atrVal*ActiveFalconImpulse))) return;

   bool bull=(watchData[idx].cachedFMa[0]>watchData[idx].cachedSMa[0]&&watchData[idx].cachedRsi[0]>50);
   bool bear=(watchData[idx].cachedFMa[0]<watchData[idx].cachedSMa[0]&&watchData[idx].cachedRsi[0]<50);

   double ask=SymbolInfoDouble(sym,SYMBOL_ASK);
   double bid=SymbolInfoDouble(sym,SYMBOL_BID);
   int toOpen=ActiveMaxPositions-CountOpenByMagic();

   if(bull) for(int i=0;i<toOpen;i++) ExecuteTrade(sym,ORDER_TYPE_BUY, ask,atrVal,TRADE_COMMENT);
   else if(bear) for(int i=0;i<toOpen;i++) ExecuteTrade(sym,ORDER_TYPE_SELL,bid,atrVal,TRADE_COMMENT);
}

void ExecuteTrade(string sym, ENUM_ORDER_TYPE type, double price, double atr, string comment)
{
   double sl=(type==ORDER_TYPE_BUY)?(price-(atr*ActiveATR_Multiplier)):(price+(atr*ActiveATR_Multiplier));
   double slDist=MathAbs(price-sl);
   double tp=GetMilkersZone(sym,(type==ORDER_TYPE_BUY)?1:-1);

   if(type==ORDER_TYPE_BUY  && tp<=price) tp=price+(atr*5.0);
   if(type==ORDER_TYPE_SELL && tp>=price) tp=price-(atr*5.0);

   // FIX: Minimum R:R gate — skip trade if reward doesn't justify risk
   double tpDist=MathAbs(tp-price);
   if(slDist<=0||tpDist/slDist<MinRRRatio){
      Print("APEX: R:R too low on ",sym," (",DoubleToString(tpDist/slDist,2),") — skipped.");
      return;
   }

   double lot=CalculateApolloLot(sym,slDist);
   int digits=(int)SymbolInfoInteger(sym,SYMBOL_DIGITS);

   if(type==ORDER_TYPE_BUY)
      trade.Buy(lot, sym,price,NormalizeDouble(sl,digits),NormalizeDouble(tp,digits),comment);
   else
      trade.Sell(lot,sym,price,NormalizeDouble(sl,digits),NormalizeDouble(tp,digits),comment);
}

//+------------------------------------------------------------------+
//| MANAGE OPEN POSITIONS                                            |
//+------------------------------------------------------------------+
void ManageOpenPositions()
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=(long)MagicNumber) continue;

      string sym  =PositionGetString(POSITION_SYMBOL);
      double cp   =PositionGetDouble(POSITION_PRICE_CURRENT);
      double op   =PositionGetDouble(POSITION_PRICE_OPEN);
      double sl   =PositionGetDouble(POSITION_SL);
      double tp   =PositionGetDouble(POSITION_TP);
      long   type =PositionGetInteger(POSITION_TYPE);
      double lots =PositionGetDouble(POSITION_VOLUME);
      int    digs =(int)SymbolInfoInteger(sym,SYMBOL_DIGITS);
      double pt   =SymbolInfoDouble(sym,SYMBOL_POINT);

      double curAtr=0;
      for(int j=0;j<totalSymbols;j++){
         if(StringFind(sym,watchData[j].sym)>=0||StringFind(watchData[j].sym,sym)>=0){
            double a[]; if(CopyBuffer(watchData[j].hAtr,0,0,1,a)==1) curAtr=a[0]; break;
         }
      }
      if(curAtr==0) continue;

      double dist=curAtr*ActiveATR_Multiplier;
      double beL =(type==POSITION_TYPE_BUY)?NormalizeDouble(op+(5*pt),digs):NormalizeDouble(op-(5*pt),digs);
      bool beOn  =(type==POSITION_TYPE_BUY)?(sl>=op+(5*pt)):(sl!=0&&sl<=op-(5*pt));

      // PARTIAL CLOSE at TP1 — FIX: tracked by ticket, not symbol
      if(UsePartialClose && !IsPartialDone(ticket) && tp!=0) {
         double slDist=MathAbs(op-sl);
         double tp1=(type==POSITION_TYPE_BUY)?NormalizeDouble(op+(slDist*TP1_RR_Ratio),digs)
                                             :NormalizeDouble(op-(slDist*TP1_RR_Ratio),digs);
         bool hit=(type==POSITION_TYPE_BUY&&cp>=tp1)||(type==POSITION_TYPE_SELL&&cp<=tp1);
         if(hit){
            double cl=NormalizeDouble(lots*(PartialClosePercent/100.0),2);
            double mn=SymbolInfoDouble(sym,SYMBOL_VOLUME_MIN);
            if(cl>=mn){
               trade.PositionClosePartial(ticket,cl);
               SetPartialDone(ticket);
               Print("APEX: Partial close (",PartialClosePercent,"%) ticket #",ticket," on ",sym);
            }
         }
      }

      // BREAK-EVEN at 90% to TP
      if(tp!=0){
         if(type==POSITION_TYPE_BUY&&(cp-op)>=((tp-op)*0.9)&&sl<op){
            trade.PositionModify(ticket,beL,tp);
            Print("APEX [",EnumToString(ActivePeriod),"]: BE BUY ",sym);
            sl=beL; beOn=true;
         } else if(type==POSITION_TYPE_SELL&&(op-cp)>=((op-tp)*0.9)&&(sl>op||sl==0)){
            trade.PositionModify(ticket,beL,tp);
            Print("APEX [",EnumToString(ActivePeriod),"]: BE SELL ",sym);
            sl=beL; beOn=true;
         }
      }

      // ATR TRAILING STOP — never overrides break-even
      if(type==POSITION_TYPE_BUY){
         double nSL=NormalizeDouble(cp-dist,digs);
         if(beOn) nSL=MathMax(nSL,beL);
         if(nSL>sl+(pt*10)) trade.PositionModify(ticket,nSL,tp);
      } else {
         double nSL=NormalizeDouble(cp+dist,digs);
         if(beOn) nSL=MathMin(nSL,beL);
         if(sl==0||nSL<sl-(pt*10)) trade.PositionModify(ticket,nSL,tp);
      }
   }
}