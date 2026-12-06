package Cache;

import Vector::*;
import ConfigReg::*;
import RegFile::*;
import RegIf::*;
import CacheRegs::*;

// 可配置路数（N 路组相联）、写回/写穿透策略与软件冲刷的一级缓存。
// 核这一侧是会停顿的目标（RegTarget），存储那一侧自己当发起方（RegManager）。

typedef struct {
  Bool stats;
  Bool writeBack;
} CacheCfg deriving (Bits, FShow);

interface CacheIfc#(numeric type aw, numeric type dw,
                    numeric type cachedBit, numeric type lines,
                    numeric type wpl, numeric type ways);
  interface RegTarget#(32, 32)  up;
  interface RegManager#(32, 32) down;
  interface RegIf#(aw, dw)      regs;
endinterface

module mkCache#(CacheCfg cfg)(CacheIfc#(aw, dw, cachedBit, lines, wpl, ways))
    provisos (Mul#(TDiv#(dw, 8), 8, dw), Add#(_z, 8, aw),
              Log#(wpl, lw), Add#(_a, lw, 32), Add#(_b, TLog#(lines), 32),
              Add#(_c, 16, dw), Add#(_d, 32, dw), Add#(_e, 8, dw), Add#(_f, 1, dw),
              Add#(_w, 1, ways));

  CacheRegsIfc#(aw, dw) r <- mkCacheRegs(CacheRegsCfg { stats: cfg.stats });

  Integer nl = valueOf(lines);
  Integer nw = valueOf(wpl);
  Integer lw = valueOf(lw);
  Integer nways = valueOf(ways);
  Integer cb = valueOf(cachedBit);

  Vector#(ways, Reg#(Bit#(lines))) vld <- replicateM(mkConfigReg(0));
  Vector#(ways, Reg#(Bit#(lines))) drt <- replicateM(mkConfigReg(0));
  Reg#(Bit#(4))                    vicPtr <- mkConfigReg(0);
  RegFile#(Bit#(10), Bit#(32))     tag <- mkRegFile(0, fromInteger(nways * nl - 1));
  RegFile#(Bit#(16), Bit#(32))     dat <- mkRegFile(0, fromInteger(nways * nl * nw - 1));

  Reg#(Bool)            busy <- mkConfigReg(False);
  Reg#(RegReq#(32, 32)) q    <- mkReg(unpack(0));
  Reg#(Bool)            ansV <- mkConfigReg(False);
  Reg#(Bit#(32))        ansD <- mkConfigReg(0);

  Reg#(Bool)     evicting <- mkConfigReg(False);
  Reg#(Bit#(32)) evictAd  <- mkConfigReg(0);
  Reg#(Bit#(16)) evictIx  <- mkConfigReg(0);
  Reg#(Bit#(4))  evictWay <- mkConfigReg(0);
  Reg#(Bit#(32)) evictLn  <- mkConfigReg(0);

  Reg#(Bool)     filling <- mkConfigReg(False);
  Reg#(Bit#(32)) fillAd  <- mkConfigReg(0);
  Reg#(Bit#(16)) fillIx  <- mkConfigReg(0);
  Reg#(Bit#(4))  fillWay <- mkConfigReg(0);
  Reg#(Bit#(32)) fillLn  <- mkConfigReg(0);

  Reg#(Bool)     thru    <- mkConfigReg(False);
  Reg#(Bool)     thruRd  <- mkConfigReg(False);

  Reg#(Bool)     flushPend[2] <- mkCReg(2, False);

  Wire#(Bool)            uV <- mkBypassWire;
  Wire#(RegReq#(32, 32)) uQ <- mkBypassWire;
  Wire#(Bool)            dRspV <- mkBypassWire;
  Wire#(RegRsp#(32))     dRspX <- mkBypassWire;

  function Bit#(10) tagIx(Bit#(32) w, Bit#(32) l) = truncate(w * fromInteger(nl) + l);
  function Bit#(32) lineOf(Bit#(32) a) = (a >> (2 + lw)) % fromInteger(nl);
  function Bit#(32) tagOf(Bit#(32) a)  = a >> (2 + lw);
  function Bit#(16) slotOf(Bit#(32) w, Bit#(32) ln, Bit#(32) word) =
      truncate(((w * fromInteger(nl) + ln) * fromInteger(nw)) + word);
  function Bit#(32) wordOf(Bit#(32) a) = (a >> 2) % fromInteger(nw);

  Bit#(32) ln = lineOf(q.addr);
  Bool hit = False;
  Bit#(4) hitW = 0;
  for (Integer w = 0; w < nways; w = w + 1) begin
    if (vld[w][ln] == 1 && tag.sub(tagIx(fromInteger(w), ln)) == tagOf(q.addr)) begin
      hit = True;
      hitW = fromInteger(w);
    end
  end
  Bit#(16) slt = slotOf(zeroExtend(hitW), ln, wordOf(q.addr));

  rule geom;
    r.geom_lines_in(fromInteger(nl));
    r.geom_wpl_in(fromInteger(nw));
    r.cfg_ways_in(fromInteger(nways));
    r.cfg_write_back_in(cfg.writeBack ? 1 : 0);
  endrule

  rule sw_latch_flush (r.ctrl_flush_wr);
    flushPend[1] <= True;
  endrule

  rule do_flush (!busy && flushPend[0]);
    for (Integer w = 0; w < nways; w = w + 1) begin
      vld[w] <= 0;
      drt[w] <= 0;
    end
    flushPend[0] <= False;
  endrule

  rule accept (uV && !busy && !flushPend[0]);
    q    <= uQ;
    busy <= True;
  endrule

  rule lookup (busy && !ansV && !evicting && !filling && !thru);
    Bool cacheable = q.addr[cb] == 1;
    if (!cacheable) begin
      thru   <= True;
      thruRd <= !q.write;
    end else if (q.write && !cfg.writeBack) begin
      if (hit) dat.upd(slt, applyStrb(dat.sub(slt), q.wdata, q.wstrb));
      thru   <= True;
      thruRd <= False;
    end else if (hit) begin
      if (cfg.stats) r.hits_in(r.hits + 1);
      if (q.write) begin
        dat.upd(slt, applyStrb(dat.sub(slt), q.wdata, q.wstrb));
        drt[hitW] <= drt[hitW] | (1 << ln);
      end else begin
        ansD <= dat.sub(slt);
      end
      ansV <= True;
    end else begin
      if (cfg.stats) r.misses_in(r.misses + 1);
      Bit#(4) vic = vicPtr;
      Bit#(32) baseAd = q.addr & ~fromInteger(nw * 4 - 1);
      fillAd  <= baseAd;
      fillIx  <= 0;
      fillWay <= vic;
      fillLn  <= ln;
      vld[vic] <= vld[vic] & ~(1 << ln);
      drt[vic] <= drt[vic] & ~(1 << ln);
      if (cfg.writeBack && vld[vic][ln] == 1 && drt[vic][ln] == 1) begin
        evicting <= True;
        evictAd  <= tag.sub(tagIx(zeroExtend(vic), ln)) << (2 + lw);
        evictIx  <= 0;
        evictWay <= vic;
        evictLn  <= ln;
      end else begin
        filling <= True;
      end
    end
  endrule

  rule evict (evicting && dRspV);
    if (evictIx + 1 == fromInteger(nw)) begin
      evicting <= False;
      filling  <= True;
    end else
      evictIx <= evictIx + 1;
  endrule

  rule fill (filling && dRspV);
    dat.upd(slotOf(zeroExtend(fillWay), fillLn, zeroExtend(fillIx)), dRspX.rdata);
    if (fillIx + 1 == fromInteger(nw)) begin
      filling      <= False;
      vld[fillWay] <= vld[fillWay] | (1 << fillLn);
      drt[fillWay] <= drt[fillWay] & ~(1 << fillLn);
      tag.upd(tagIx(zeroExtend(fillWay), fillLn), tagOf(fillAd));
      vicPtr <= (fillWay + 1 >= fromInteger(nways)) ? 0 : (fillWay + 1);
    end else
      fillIx <= fillIx + 1;
  endrule

  rule thruDone (thru && dRspV);
    thru <= False;
    ansD <= thruRd ? dRspX.rdata : 0;
    ansV <= True;
  endrule

  rule finish (ansV);
    ansV <= False;
    busy <= False;
  endrule

  interface RegTarget up;
    method Action req(Bool v, RegReq#(32, 32) x);
      uV._write(v);
      uQ._write(x);
    endmethod
    method Bool ready = !busy && !flushPend[0];
    method Bool rspValid = ansV;
    method RegRsp#(32) rsp = RegRsp { rdata: ansD, err: False };
  endinterface

  interface RegManager down;
    method Bool valid = evicting || filling || thru;
    method RegReq#(32, 32) req =
      thru ? q
           : (evicting
              ? RegReq { addr: evictAd + (zeroExtend(evictIx) << 2), write: True,
                         wdata: dat.sub(slotOf(zeroExtend(evictWay), evictLn, zeroExtend(evictIx))),
                         wstrb: 4'hF }
              : RegReq { addr: fillAd + (zeroExtend(fillIx) << 2), write: False,
                         wdata: 0, wstrb: 4'hF });
    method Action ready(Bool v); noAction; endmethod
    method Action resp(Bool v, RegRsp#(32) x);
      dRspV._write(v);
      dRspX._write(x);
    endmethod
  endinterface

  interface regs = r.regs;
endmodule

endpackage
