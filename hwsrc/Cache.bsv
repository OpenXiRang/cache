package Cache;

import Vector::*;
import ConfigReg::*;
import RegFile::*;
import RegIf::*;
import Ecc::*;
import CacheRegs::*;

// Configurable N-way set-associative L1/L2/L3 cache with FIFO/PLRU/LRU/Random,
// write-back/write-through, Hsiao SECDED ECC, Zicbom, and RegTarget/RegManager cascade.

typedef struct {
  Integer level;
  String  repl;
  Bool    stats;
  Bool    writeBack;
  Bool    ecc;
  Bool    zicbom;
} CacheCfg;

interface CacheIfc#(numeric type aw, numeric type dw,
                    numeric type cachedBit, numeric type lines,
                    numeric type wpl, numeric type ways);
  interface RegTarget#(32, 32)  up;
  interface RegManager#(32, 32) down;
  interface RegIf#(aw, dw)      regs;
endinterface

function Bit#(32) applyStrb(Bit#(32) oldD, Bit#(32) newD, Bit#(4) strb);
  Bit#(32) res = oldD;
  if (strb[0] == 1) res[7:0]   = newD[7:0];
  if (strb[1] == 1) res[15:8]  = newD[15:8];
  if (strb[2] == 1) res[23:16] = newD[23:16];
  if (strb[3] == 1) res[31:24] = newD[31:24];
  return res;
endfunction

module mkCache#(CacheCfg cfg)(CacheIfc#(aw, dw, cachedBit, lines, wpl, ways))
    provisos (Mul#(TDiv#(dw, 8), 8, dw), Add#(_z, 8, aw),
              Log#(wpl, lw), Add#(_a, lw, 32), Add#(_b, TLog#(lines), 32),
              Add#(_c, 16, dw), Add#(_d, 32, dw), Add#(_e, 8, dw), Add#(_f, 1, dw),
              Add#(_g, 2, dw), Add#(_h, 4, dw), Add#(_w, 1, ways));

  CacheRegsIfc#(aw, dw) r <- mkCacheRegs(CacheRegsCfg {
    stats: cfg.stats,
    zicbom: cfg.zicbom,
    ecc: cfg.ecc
  });

  Integer nl = valueOf(lines);
  Integer nw = valueOf(wpl);
  Integer lw = valueOf(lw);
  Integer nways = valueOf(ways);
  Integer cb = valueOf(cachedBit);

  Vector#(ways, Reg#(Bit#(lines))) vld <- replicateM(mkConfigReg(0));
  Vector#(ways, Reg#(Bit#(lines))) drt <- replicateM(mkConfigReg(0));
  Reg#(Bit#(4))                    vicPtr <- mkConfigReg(0);
  Reg#(Bit#(16))                   lfsr   <- mkConfigReg(16'hACE1);
  Vector#(lines, Reg#(Bit#(7)))    plru   <- replicateM(mkConfigReg(0));
  Vector#(lines, Reg#(Bit#(32))) lruAge <- replicateM(mkConfigReg(32'h76543210));

  Vector#(ways, RegFile#(Bit#(8), Bit#(32))) tag <- replicateM(mkRegFile(0, fromInteger(nl - 1)));
  RegFile#(Bit#(16), Bit#(32))     dat <- mkRegFile(0, fromInteger(nways * nl * nw - 1));
  RegFile#(Bit#(16), Bit#(7))      datPar = interface RegFile;
    method Action upd(Bit#(16) a, Bit#(7) d) = noAction;
    method Bit#(7) sub(Bit#(16) a) = 0;
  endinterface;
  if (cfg.ecc) datPar <- mkRegFile(0, fromInteger(nways * nl * nw - 1));

  Reg#(Bool)            busy   <- mkConfigReg(False);
  Reg#(RegReq#(32, 32)) q      <- mkReg(unpack(0));
  Reg#(Bool)            ansV   <- mkConfigReg(False);
  Reg#(Bit#(32))        ansD   <- mkConfigReg(0);
  Reg#(Bool)            ansErr <- mkConfigReg(False);

  Reg#(Bool)     evicting <- mkConfigReg(False);
  Reg#(Bool)     evictCbo <- mkConfigReg(False);
  Reg#(Bit#(32)) evictAd  <- mkConfigReg(0);
  Reg#(Bit#(16)) evictIx  <- mkConfigReg(0);
  Reg#(Bit#(4))  evictWay <- mkConfigReg(0);
  Reg#(Bit#(32)) evictLn  <- mkConfigReg(0);

  Reg#(Bool)     filling <- mkConfigReg(False);
  Reg#(Bit#(32)) fillAd  <- mkConfigReg(0);
  Reg#(Bit#(16)) fillIx  <- mkConfigReg(0);
  Reg#(Bit#(4))  fillWay <- mkConfigReg(0);
  Reg#(Bit#(32)) fillLn  <- mkConfigReg(0);

  Reg#(Bool)     thru         <- mkConfigReg(False);
  Reg#(Bool)     thruRd       <- mkConfigReg(False);
  Reg#(Bool)     downInflight <- mkConfigReg(False);

  Reg#(Bool)     flushPend[2] <- mkCReg(2, False);
  Reg#(Bool)     cboPend[2]   <- mkCReg(2, False);
  Reg#(Bit#(2))  cboCmdR      <- mkConfigReg(0);

  function Bit#(7) parOf(Bit#(32) w);
    Bit#(39) enc = eccEncode32(w);
    return truncate(enc >> 32);
  endfunction

  function Bit#(7) parInj(Bit#(32) w);
    return parOf(w) ^ {5'b0, cfg.ecc ? r.ecc_inj : 2'b0};
  endfunction

  Wire#(Bool)            uV    <- mkBypassWire;
  Wire#(RegReq#(32, 32)) uQ    <- mkBypassWire;
  Wire#(Bool)            dRdy  <- mkDWire(True);
  Wire#(Bool)            dRspV <- mkBypassWire;
  Wire#(RegRsp#(32))     dRspX <- mkBypassWire;

  function Bit#(8) tagLn(Bit#(32) l) = truncate(l);
  function Bit#(32) lineOf(Bit#(32) a) = (a >> (2 + lw)) % fromInteger(nl);
  function Bit#(32) tagOf(Bit#(32) a)  = a >> (2 + lw);
  function Bit#(16) slotOf(Bit#(32) w, Bit#(32) ln, Bit#(32) word) =
      truncate(((w * fromInteger(nl) + ln) * fromInteger(nw)) + word);
  function Bit#(32) wordOf(Bit#(32) a) = (a >> 2) % fromInteger(nw);

  function Bit#(4) pickVictim(Bit#(32) sIdx);
    if (nways == 1) return 0;
    else if (cfg.repl == "random") begin
      return truncate(lfsr % fromInteger(nways));
    end else if (cfg.repl == "plru") begin
      Bit#(7) p = plru[sIdx];
      if (nways == 2) return zeroExtend(p[0]);
      else if (nways == 4) begin
        Bit#(1) b0 = p[0];
        Bit#(1) b1 = (b0 == 0) ? p[1] : p[2];
        return {2'b0, b0, b1};
      end else begin
        Bit#(1) b0 = p[0];
        Bit#(1) b1 = (b0 == 0) ? p[1] : p[2];
        Bit#(1) b2 = (b0 == 0) ? ((b1 == 0) ? p[3] : p[4]) : ((b1 == 0) ? p[5] : p[6]);
        return {1'b0, b0, b1, b2};
      end
    end else if (cfg.repl == "lru") begin
      Bit#(4) bestW = 0;
      Bit#(4) bestAge = 0;
      Bit#(32) packedAge = lruAge[sIdx];
      for (Integer w = 0; w < nways; w = w + 1) begin
        Bit#(4) age = packedAge[(w*4)+3 : w*4];
        if (age >= bestAge) begin
          bestAge = age;
          bestW = fromInteger(w);
        end
      end
      return bestW;
    end else begin
      return vicPtr;
    end
  endfunction

  function Action touchRepl(Bit#(32) sIdx, Bit#(4) w);
    return action
      if (cfg.repl == "plru" && nways > 1) begin
        Bit#(7) p = plru[sIdx];
        if (nways == 2) begin
          p[0] = ~w[0];
        end else if (nways == 4) begin
          p[0] = ~w[1];
          if (w[1] == 0) p[1] = ~w[0]; else p[2] = ~w[0];
        end else if (nways == 8) begin
          p[0] = ~w[2];
          if (w[2] == 0) begin
            p[1] = ~w[1];
            if (w[1] == 0) p[3] = ~w[0]; else p[4] = ~w[0];
          end else begin
            p[2] = ~w[1];
            if (w[1] == 0) p[5] = ~w[0]; else p[6] = ~w[0];
          end
        end
        plru[sIdx] <= p;
      end else if (cfg.repl == "lru" && nways > 1) begin
        Bit#(32) packedAge = lruAge[sIdx];
        Bit#(32) nextAge = packedAge;
        Bit#(4) cur = (packedAge >> (w * 4))[3:0];
        for (Integer i = 0; i < nways; i = i + 1) begin
          Bit#(4) oldA = packedAge[(i*4)+3 : i*4];
          Bit#(4) newA = (fromInteger(i) == w) ? 0 : ((oldA < cur || cur == 0) ? (oldA + 1) : oldA);
          nextAge[(i*4)+3 : i*4] = newA;
        end
        lruAge[sIdx] <= nextAge;
      end
    endaction;
  endfunction

  Bit#(32) ln = lineOf(q.addr);
  Vector#(ways, Bit#(32)) lnTags = newVector;
  Bool hit = False;
  Bit#(4) hitW = 0;
  for (Integer w = 0; w < nways; w = w + 1) begin
    lnTags[w] = tag[w].sub(tagLn(ln));
    if (vld[w][ln] == 1 && lnTags[w] == tagOf(q.addr)) begin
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
    r.cfg_level_in(fromInteger(cfg.level));
    r.arch_id_in(32'h0600_0022);
    r.cap_in({28'b0, pack(cfg.zicbom), pack(cfg.ecc), pack(cfg.writeBack), pack(cfg.stats)});
    r.version_in(32'h0003_0000);
  endrule

  rule step_lfsr;
    lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
  endrule

  rule sw_latch_flush (r.ctrl_flush_wr);
    flushPend[1] <= True;
  endrule

  rule sw_latch_cbo (cfg.zicbom && r.cbo_cmd_wr);
    cboPend[1] <= True;
    cboCmdR    <= r.cbo_cmd;
  endrule

  rule do_flush (!busy && flushPend[0]);
    for (Integer w = 0; w < nways; w = w + 1) begin
      vld[w] <= 0;
      drt[w] <= 0;
    end
    for (Integer s = 0; s < nl; s = s + 1) begin
      plru[s] <= 0;
      lruAge[s] <= 32'h76543210;
    end
    flushPend[0] <= False;
  endrule

  rule do_cbo (cfg.zicbom && !busy && !flushPend[0] && cboPend[0] && !evicting);
    Bit#(32) cboLn = lineOf(r.cbo_addr);
    Vector#(ways, Bit#(32)) cboTags = newVector;
    Bool cboHit = False;
    Bit#(4) cboW = 0;
    for (Integer w = 0; w < nways; w = w + 1) begin
      cboTags[w] = tag[w].sub(tagLn(cboLn));
      if (vld[w][cboLn] == 1 && cboTags[w] == tagOf(r.cbo_addr)) begin
        cboHit = True;
        cboW = fromInteger(w);
      end
    end
    if (!cboHit) begin
      cboPend[0] <= False;
    end else if (cboCmdR == 0) begin
      vld[cboW] <= vld[cboW] & ~(1 << cboLn);
      drt[cboW] <= drt[cboW] & ~(1 << cboLn);
      cboPend[0] <= False;
    end else if (cfg.writeBack && drt[cboW][cboLn] == 1) begin
      evicting <= True;
      evictCbo <= True;
      evictAd  <= cboTags[cboW] << (2 + lw);
      evictIx  <= 0;
      evictWay <= cboW;
      evictLn  <= cboLn;
      drt[cboW] <= drt[cboW] & ~(1 << cboLn);
      if (cboCmdR == 2) vld[cboW] <= vld[cboW] & ~(1 << cboLn);
    end else begin
      if (cboCmdR == 2) vld[cboW] <= vld[cboW] & ~(1 << cboLn);
      cboPend[0] <= False;
    end
  endrule

  rule accept (uV && !busy && !flushPend[0] && !cboPend[0]);
    q    <= uQ;
    busy <= True;
  endrule

  rule lookup (busy && !ansV && !evicting && !filling && !thru);
    Bool cacheable = q.addr[cb] == 1;
    if (!cacheable) begin
      thru   <= True;
      thruRd <= !q.write;
    end else if (q.write && !cfg.writeBack) begin
      if (hit) begin
        Bit#(32) baseD = dat.sub(slt);
        if (cfg.ecc && q.wstrb != 4'hF) begin
          match {.corrD, .ce, .ue} = eccDecode32({datPar.sub(slt), baseD});
          baseD = corrD;
        end
        Bit#(32) nw_d = applyStrb(baseD, q.wdata, q.wstrb);
        dat.upd(slt, nw_d);
        if (cfg.ecc) datPar.upd(slt, parInj(nw_d));
        touchRepl(ln, hitW);
      end
      thru   <= True;
      thruRd <= False;
    end else if (hit) begin
      if (cfg.stats) r.hits_in(r.hits + 1);
      touchRepl(ln, hitW);
      Bit#(32) rawD = dat.sub(slt);
      match {.corrD, .ce, .ue} = eccDecode32({datPar.sub(slt), rawD});
      Bit#(32) readD = cfg.ecc ? corrD : rawD;
      if (cfg.ecc && ce) r.ecc_sts_ce_cnt_in(r.ecc_sts_ce_cnt + 1);
      if (cfg.ecc && ue) r.ecc_sts_ue_cnt_in(r.ecc_sts_ue_cnt + 1);
      if (q.write) begin
        Bit#(32) nw_d = applyStrb(readD, q.wdata, q.wstrb);
        dat.upd(slt, nw_d);
        if (cfg.ecc) datPar.upd(slt, parInj(nw_d));
        drt[hitW] <= drt[hitW] | (1 << ln);
        ansErr <= cfg.ecc && (q.wstrb != 4'hF) && ue;
      end else begin
        ansD <= readD;
        ansErr <= cfg.ecc && ue;
      end
      ansV <= True;
    end else begin
      if (cfg.stats) r.misses_in(r.misses + 1);
      Bit#(4) vic = pickVictim(ln);
      Bit#(32) baseAd = q.addr & ~fromInteger(nw * 4 - 1);
      fillAd  <= baseAd;
      fillIx  <= 0;
      fillWay <= vic;
      fillLn  <= ln;
      vld[vic] <= vld[vic] & ~(1 << ln);
      drt[vic] <= drt[vic] & ~(1 << ln);
      if (cfg.writeBack && vld[vic][ln] == 1 && drt[vic][ln] == 1) begin
        evicting <= True;
        evictCbo <= False;
        evictAd  <= lnTags[vic] << (2 + lw);
        evictIx  <= 0;
        evictWay <= vic;
        evictLn  <= ln;
      end else begin
        filling <= True;
      end
    end
  endrule

  rule down_track ((evicting || filling || thru) && !downInflight && dRdy && !dRspV);
    downInflight <= True;
  endrule

  rule evict (evicting && dRspV);
    downInflight <= False;
    if (evictIx + 1 == fromInteger(nw)) begin
      evicting <= False;
      if (evictCbo) begin
        evictCbo   <= False;
        cboPend[0] <= False;
      end else begin
        filling <= True;
      end
    end else
      evictIx <= evictIx + 1;
  endrule

  rule fill (filling && dRspV);
    downInflight <= False;
    dat.upd(slotOf(zeroExtend(fillWay), fillLn, zeroExtend(fillIx)), dRspX.rdata);
    if (cfg.ecc) datPar.upd(slotOf(zeroExtend(fillWay), fillLn, zeroExtend(fillIx)), parInj(dRspX.rdata));
    if (fillIx + 1 == fromInteger(nw)) begin
      filling      <= False;
      vld[fillWay] <= vld[fillWay] | (1 << fillLn);
      drt[fillWay] <= drt[fillWay] & ~(1 << fillLn);
      for (Integer w = 0; w < nways; w = w + 1) if (fillWay == fromInteger(w)) tag[w].upd(tagLn(fillLn), tagOf(fillAd));
      touchRepl(fillLn, fillWay);
      vicPtr <= (fillWay + 1 >= fromInteger(nways)) ? 0 : (fillWay + 1);
    end else
      fillIx <= fillIx + 1;
  endrule

  rule thruDone (thru && dRspV);
    downInflight <= False;
    thru <= False;
    ansD <= thruRd ? dRspX.rdata : 0;
    ansErr <= dRspX.err;
    ansV <= True;
  endrule

  rule finish (ansV);
    ansV <= False;
    ansErr <= False;
    busy <= False;
  endrule

  interface RegTarget up;
    method Action req(Bool v, RegReq#(32, 32) x);
      uV._write(v);
      uQ._write(x);
    endmethod
    method Bool ready = !busy && !flushPend[0] && !cboPend[0];
    method Bool rspValid = ansV;
    method RegRsp#(32) rsp = RegRsp { rdata: ansD, err: ansErr };
  endinterface

  interface RegManager down;
    method Bool valid = (evicting || filling || thru) && !downInflight;
    method RegReq#(32, 32) req =
      thru ? q
           : (evicting
              ? RegReq { addr: evictAd + (zeroExtend(evictIx) << 2), write: True,
                         wdata: (cfg.ecc ? tpl_1(eccDecode32({datPar.sub(slotOf(zeroExtend(evictWay), evictLn, zeroExtend(evictIx))),
                                                               dat.sub(slotOf(zeroExtend(evictWay), evictLn, zeroExtend(evictIx)))}))
                                         : dat.sub(slotOf(zeroExtend(evictWay), evictLn, zeroExtend(evictIx)))),
                         wstrb: 4'hF }
              : RegReq { addr: fillAd + (zeroExtend(fillIx) << 2), write: False,
                         wdata: 0, wstrb: 4'hF });
    method Action ready(Bool v);
      dRdy._write(v);
    endmethod
    method Action resp(Bool v, RegRsp#(32) x);
      dRspV._write(v);
      dRspX._write(x);
    endmethod
  endinterface

  interface regs = r.regs;
endmodule

endpackage
