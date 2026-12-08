"""cache 的行为测试台：覆盖 N 路组相联、写回策略与软件冲刷。"""
import json
import math
import pathlib
import sys

out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
out.mkdir(parents=True, exist_ok=True)
cfg = json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}
label = cfg.get("label", "")
k = cfg.get("knobs", {})
lines = int(k.get("lines", 8))
wpl = int(k.get("wpl", 4))
ways = int(k.get("ways", 1))
level = int(k.get("level", 1))
repl = str(k.get("repl", "fifo"))
stats = bool(k.get("stats", True))
write_back = bool(k.get("writeBack", False))
ecc = bool(k.get("ecc", False))
zicbom = bool(k.get("zicbom", False))
cbit = int(k.get("cachedBit", 31))

LAT = 4
STEPS = 32
SPAN = 16

lw = int(math.log2(wpl)) if wpl > 1 else 0
sets = [[None] * ways for _ in range(lines)]
vic_ptr = 0
hits = misses = 0
cacheable = bool((0x8000_0000 >> cbit) & 1)
for s in range(STEPS if cacheable else 0):
    w = s % SPAN
    ln = (w >> lw) % lines
    tg = w >> lw
    st = sets[ln]
    if tg in st:
        hits += 1
    else:
        misses += 1
        st[vic_ptr] = tg
        vic_ptr = (vic_ptr + 1) % ways
        hits += 1

cap_val = (int(zicbom) << 3) | (int(ecc) << 2) | (int(write_back) << 1) | int(stats)

txt = f'''package Cache{label}Tb;

import Vector::*;
import ConfigReg::*;
import RegFile::*;
import RegIf::*;
import Cache::*;

// 由 htest/mkcachetb.py 生成，勿手改。
// 这一点：lines={lines} wpl={wpl} ways={ways} stats={stats} writeBack={write_back} ecc={ecc} zicbom={zicbom}

(* synthesize *)
module mkCache{label}Tb(Empty);
  CacheIfc#(8, 32, {cbit}, {lines}, {wpl}, {ways}) c <- mkCache(CacheCfg {{
    level: {level},
    repl: "{repl}",
    stats: {str(stats).title()},
    writeBack: {str(write_back).title()},
    ecc: {str(ecc).title()},
    zicbom: {str(zicbom).title()}
  }});

  Reg#(Bit#(8))  wait_ <- mkConfigReg(0);
  Reg#(Bit#(32)) cyc   <- mkConfigReg(0);
  Reg#(Bit#(32)) step  <- mkConfigReg(0);
  Reg#(Bool)     bad   <- mkConfigReg(False);
  // 真实后备存储（64 字），用于验证写回脏行与冲刷后重读一致性
  RegFile#(Bit#(6), Bit#(32)) memArr <- mkRegFileFull();
  Reg#(Bool)     memInit <- mkConfigReg(False);
  Reg#(Bit#(6))  initIdx  <- mkConfigReg(0);
  Reg#(Bit#(3))  phase    <- mkConfigReg(0);  // 0=init, 1=read_sweep, 2=p2, 3=wb_evict, 4=done
  Reg#(Bool)     inflight <- mkConfigReg(False);

  Bit#(32) base = 32'h8000_0000;
  function Bit#(32) addrAt(Bit#(32) i) = base + ((i % {SPAN}) << 2);

  rule tick;
    cyc <= cyc + 1;
    if (cyc > 60000) begin
      $display("TIMEOUT at phase %0d step %0d", phase, step);
      $finish(1);
    end
  endrule

  rule do_init (phase == 0);
    memArr.upd(initIdx, base + (zeroExtend(initIdx) << 2));
    if (initIdx == 63) phase <= 1;
    else initIdx <= initIdx + 1;
  endrule

  rule mem (phase != 0);
    Bool go = wait_ >= {LAT};
    if (c.down.valid && !go) wait_ <= wait_ + 1;
    else wait_ <= 0;
    if (c.down.valid && go && c.down.req.write) begin
      Bit#(6) idx = truncate(c.down.req.addr >> 2);
      memArr.upd(idx, applyStrb(memArr.sub(idx), c.down.req.wdata, c.down.req.wstrb));
    end
    c.down.ready(c.down.valid && go);
    c.down.resp(c.down.valid && go,
                RegRsp {{ rdata: memArr.sub(truncate(c.down.req.addr >> 2)), err: False }});
  endrule

  rule drive_p1 (phase == 1);
    Bool send = !inflight && step < {STEPS};
    c.up.req(send, RegReq {{ addr: addrAt(step), write: False, wdata: 0, wstrb: 4'hF }});
    if (send && c.up.ready) inflight <= True;
  endrule

  rule take_p1 (phase == 1 && step < {STEPS} && c.up.rspValid);
    inflight <= False;
    if (c.up.rsp.rdata != addrAt(step)) begin
      $display("FAIL at step %0d addr %08h: got %08h", step, addrAt(step), c.up.rsp.rdata);
      bad <= True;
    end
    if (step + 1 == {STEPS}) phase <= 2;
    step <= step + 1;
  endrule

  Reg#(Bit#(3)) p2Step <- mkConfigReg(0);
  // 验证 hits/cfg/ID 寄存器并触发冲刷
  rule check_p2_hits (phase == 2 && p2Step == 0);
    let hv <- c.regs.access(RegReq {{ addr: 0, write: False, wdata: 0, wstrb: 4'hF }});
    if ({str(stats).title()} && hv.rdata != {hits}) begin
      $display("FAIL hits %0d, want {hits}", hv.rdata);
      bad <= True;
    end
    if (!{str(stats).title()} && hv.rdata != 0) begin
      $display("FAIL stats are off yet hits reads %0d", hv.rdata);
      bad <= True;
    end
    p2Step <= 1;
  endrule

  rule check_p2_cfg (phase == 2 && p2Step == 1);
    let cv <- c.regs.access(RegReq {{ addr: 12, write: False, wdata: 0, wstrb: 4'hF }});
    if (cv.rdata[7:0] != {ways}) begin
      $display("FAIL cfg.ways %0d, want {ways}", cv.rdata[7:0]);
      bad <= True;
    end
    p2Step <= 2;
  endrule

  rule check_p2_arch (phase == 2 && p2Step == 2);
    let av <- c.regs.access(RegReq {{ addr: 244, write: False, wdata: 0, wstrb: 4'hF }});
    if (av.rdata != 32'h06000022) begin
      $display("FAIL arch_id %08h, want 06000022", av.rdata);
      bad <= True;
    end
    p2Step <= 3;
  endrule

  rule check_p2_cap (phase == 2 && p2Step == 3);
    let kv <- c.regs.access(RegReq {{ addr: 248, write: False, wdata: 0, wstrb: 4'hF }});
    if (kv.rdata != 32'h{cap_val:08X}) begin
      $display("FAIL cap %08h, want {cap_val:08X}", kv.rdata);
      bad <= True;
    end
    p2Step <= 4;
  endrule

  rule check_p2_ver (phase == 2 && p2Step == 4);
    let vv <- c.regs.access(RegReq {{ addr: 252, write: False, wdata: 0, wstrb: 4'hF }});
    if (vv.rdata != 32'h00030000) begin
      $display("FAIL version %08h, want 00030000", vv.rdata);
      bad <= True;
    end
    p2Step <= 5;
  endrule

  rule check_p2_flush (phase == 2 && p2Step == 5);
    let _ <- c.regs.access(RegReq {{ addr: 16, write: True, wdata: 1, wstrb: 4'hF }});
    phase <= 3;
  endrule

  // 写回测试：写 0x8000_0000，再连续读 {ways}+1 个同组地址挤出脏行（或写穿透直接落 memArr）
  Bit#(32) stride = fromInteger({lines} * {wpl} * 4);
  Reg#(Bit#(8)) wbStep <- mkConfigReg(0);
  rule drive_p3 (phase == 3);
    Bool isWr = (wbStep == 0);
    Bit#(32) ad = (wbStep <= {ways}) ? (base + zeroExtend(wbStep) * stride) : base;
    Bool send = !inflight && wbStep <= {ways} + 1;
    c.up.req(send, RegReq {{ addr: ad, write: isWr, wdata: 32'hCAFEBABE, wstrb: 4'hF }});
    if (send && c.up.ready) inflight <= True;
  endrule

  rule take_p3 (phase == 3 && c.up.rspValid);
    inflight <= False;
    if (wbStep == {ways} + 1) begin
      if (c.up.rsp.rdata != 32'hCAFEBABE) begin
        $display("FAIL write/evict verify: got %08h want CAFEBABE", c.up.rsp.rdata);
        bad <= True;
      end
      phase <= 4;
    end
    wbStep <= wbStep + 1;
  endrule

  Reg#(Bit#(4)) eccStep <- mkConfigReg(0);
  rule skip_p4 (phase == 4 && !{str(ecc and cacheable).title()});
    phase <= 5;
  endrule

  rule reg_p4 (phase == 4 && {str(ecc and cacheable).title()} && !inflight &&
               (eccStep == 0 || eccStep == 2 || eccStep == 4 || eccStep == 5 || eccStep == 7 || eccStep == 9));
    if (eccStep == 0) begin
      let _ <- c.regs.access(RegReq {{ addr: 32, write: True, wdata: 1, wstrb: 4'hF }});
      eccStep <= 1;
    end else if (eccStep == 2) begin
      let _ <- c.regs.access(RegReq {{ addr: 32, write: True, wdata: 0, wstrb: 4'hF }});
      eccStep <= 3;
    end else if (eccStep == 4) begin
      let sv <- c.regs.access(RegReq {{ addr: 28, write: False, wdata: 0, wstrb: 4'hF }});
      if (sv.rdata[15:0] != 1) begin
        $display("FAIL ecc ce_cnt=%0d, want 1", sv.rdata[15:0]);
        bad <= True;
      end
      eccStep <= 5;
    end else if (eccStep == 5) begin
      let _ <- c.regs.access(RegReq {{ addr: 32, write: True, wdata: 3, wstrb: 4'hF }});
      eccStep <= 6;
    end else if (eccStep == 7) begin
      let _ <- c.regs.access(RegReq {{ addr: 32, write: True, wdata: 0, wstrb: 4'hF }});
      eccStep <= 8;
    end else if (eccStep == 9) begin
      let sv <- c.regs.access(RegReq {{ addr: 28, write: False, wdata: 0, wstrb: 4'hF }});
      if (sv.rdata[31:16] != 1) begin
        $display("FAIL ecc ue_cnt=%0d, want 1", sv.rdata[31:16]);
        bad <= True;
      end
      phase <= 5;
    end
  endrule

  rule drive_p4 (phase == 4 && {str(ecc and cacheable).title()} &&
                 (eccStep == 1 || eccStep == 3 || eccStep == 6 || eccStep == 8));
    Bool isWr = (eccStep == 1 || eccStep == 6);
    Bit#(32) wd = (eccStep == 1) ? 32'h11223344 : 32'h55667788;
    Bool send = !inflight;
    c.up.req(send, RegReq {{ addr: base, write: isWr, wdata: wd, wstrb: 4'hF }});
    if (send && c.up.ready) inflight <= True;
  endrule

  rule take_p4 (phase == 4 && {str(ecc and cacheable).title()} && c.up.rspValid);
    inflight <= False;
    if (eccStep == 3 && (c.up.rsp.err || c.up.rsp.rdata != 32'h11223344)) begin
      $display("FAIL ecc CE read: err=%0d rdata=%08h", c.up.rsp.err, c.up.rsp.rdata);
      bad <= True;
    end
    if (eccStep == 8 && !c.up.rsp.err) begin
      $display("FAIL ecc UE read did not raise err");
      bad <= True;
    end
    eccStep <= eccStep + 1;
  endrule

  Reg#(Bit#(3)) cboStep <- mkConfigReg(0);
  rule skip_p5 (phase == 5 && !{str(zicbom and cacheable).title()});
    phase <= 6;
  endrule

  rule drive_p5_mem (phase == 5 && {str(zicbom and cacheable).title()} && (cboStep == 0 || cboStep == 3));
    Bool isWr = (cboStep == 0);
    Bool send = !inflight;
    c.up.req(send, RegReq {{ addr: base + 4, write: isWr, wdata: 32'hDEADBEEF, wstrb: 4'hF }});
    if (send && c.up.ready) inflight <= True;
  endrule

  rule take_p5_mem (phase == 5 && {str(zicbom and cacheable).title()} && c.up.rspValid);
    inflight <= False;
    if (cboStep == 0) cboStep <= 1;
    else if (cboStep == 3) begin
      if (c.up.rsp.rdata != 32'hDEADBEEF) begin
        $display("FAIL zicbom flush read: got %08h want DEADBEEF", c.up.rsp.rdata);
        bad <= True;
      end
      phase <= 6;
    end
  endrule

  rule reg_p5 (phase == 5 && {str(zicbom and cacheable).title()} && !inflight && (cboStep == 1 || cboStep == 2));
    if (cboStep == 1) begin
      let _ <- c.regs.access(RegReq {{ addr: 20, write: True, wdata: base + 4, wstrb: 4'hF }});
      cboStep <= 2;
    end else if (cboStep == 2) begin
      let _ <- c.regs.access(RegReq {{ addr: 24, write: True, wdata: 2, wstrb: 4'hF }});
      cboStep <= 3;
    end
  endrule

  rule fin (phase == 6);
    if (bad) $display("FAILED");
    else $display("PASS cache: {hits} hits, {misses} misses (ways={ways} wb={str(write_back).lower()}) in %0d cycles", cyc);
    $finish(bad ? 1 : 0);
  endrule
endmodule

endpackage
'''
(out / f"Cache{label}Tb.bsv").write_text(txt, encoding="utf-8")
print(f"  cache 行为测试台就位：lines={lines} wpl={wpl} ways={ways} writeBack={write_back} "
      f"（期望 {hits} 命中 {misses} 缺失）")
