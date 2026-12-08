package CascadeTb;

import ConfigReg::*;
import RegFile::*;
import RegIf::*;
import Cache::*;

(* synthesize *)
module mkCascadeTb(Empty);
  CacheIfc#(8, 32, 31, 4, 4, 2) l1 <- mkCache(CacheCfg {
    level: 1, repl: "plru", stats: True, writeBack: True, ecc: False, zicbom: True
  });
  CacheIfc#(8, 32, 31, 8, 4, 4) l2 <- mkCache(CacheCfg {
    level: 2, repl: "lru", stats: True, writeBack: True, ecc: True, zicbom: False
  });
  CacheIfc#(8, 32, 31, 16, 4, 8) l3 <- mkCache(CacheCfg {
    level: 3, repl: "plru", stats: True, writeBack: True, ecc: False, zicbom: False
  });

  // L1 <-> L2 <-> L3 cascade via RegManager/RegTarget
  rule l1_l2_req;
    l2.up.req(l1.down.valid, l1.down.req);
    l1.down.ready(l2.up.ready);
  endrule
  rule l1_l2_rsp;
    l1.down.resp(l2.up.rspValid, l2.up.rsp);
  endrule

  rule l2_l3_req;
    l3.up.req(l2.down.valid, l2.down.req);
    l2.down.ready(l3.up.ready);
  endrule
  rule l2_l3_rsp;
    l2.down.resp(l3.up.rspValid, l3.up.rsp);
  endrule

  // Stalled 4-cycle backing memory on L3.down
  RegFile#(Bit#(10), Bit#(32)) mem <- mkRegFileFull;
  Reg#(Bool) memBusy <- mkConfigReg(False);
  Reg#(Bit#(3)) memWait <- mkConfigReg(0);
  Reg#(RegReq#(32, 32)) memReq <- mkConfigReg(unpack(0));
  Reg#(Bool) memRspV <- mkConfigReg(False);
  Reg#(Bit#(32)) memRspD <- mkConfigReg(0);
  Reg#(Bit#(32)) memWrites <- mkConfigReg(0);

  rule mem_drv;
    l3.down.ready(!memBusy);
    l3.down.resp(memRspV, RegRsp { rdata: memRspD, err: False });
  endrule

  rule mem_acc (!memBusy && !memRspV && l3.down.valid);
    memReq <= l3.down.req;
    memBusy <= True;
    memWait <= 3;
  endrule

  rule mem_step (memBusy);
    if (memWait == 0) begin
      Bit#(10) idx = truncate(memReq.addr >> 2);
      if (memReq.write) begin
        mem.upd(idx, memReq.wdata);
        memWrites <= memWrites + 1;
      end
      memRspD <= memReq.write ? 0 : (mem.sub(idx) ^ 32'h0000_0000);
      memRspV <= True;
      memBusy <= False;
    end else begin
      memWait <= memWait - 1;
    end
  endrule

  rule mem_clr (memRspV);
    memRspV <= False;
  endrule

  Reg#(Bit#(4)) st <- mkConfigReg(0);
  Reg#(Bool) inflight <- mkConfigReg(False);
  Reg#(Bool) bad <- mkConfigReg(False);
  Reg#(Bit#(16)) cyc <- mkConfigReg(0);

  rule tick;
    cyc <= cyc + 1;
    if (cyc > 20000) begin
      $display("TIMEOUT CascadeTb st=%0d", st);
      $finish(1);
    end
  endrule

  rule step_test;
    if (st == 0) begin
      // Check level discovery on L1, L2, L3
      let c1 <- l1.regs.access(RegReq { addr: 12, write: False, wdata: 0, wstrb: 0 });
      let c2 <- l2.regs.access(RegReq { addr: 12, write: False, wdata: 0, wstrb: 0 });
      let c3 <- l3.regs.access(RegReq { addr: 12, write: False, wdata: 0, wstrb: 0 });
      if (c1.rdata[15:12] != 4'd1 || c2.rdata[15:12] != 4'd2 || c3.rdata[15:12] != 4'd3) begin
        $display("FAIL CascadeTb levels: %0d %0d %0d", c1.rdata[15:12], c2.rdata[15:12], c3.rdata[15:12]);
        bad <= True;
      end
      mem.upd(10'h000, 32'h1234_5678);
      st <= 1;
    end else if (st == 1) begin
      // Cold read 0x8000_0000 (misses L1->L2->L3->Mem)
      Bool send = !inflight;
      l1.up.req(send, RegReq { addr: 32'h8000_0000, write: False, wdata: 0, wstrb: 0 });
      if (send && l1.up.ready) inflight <= True;
      if (l1.up.rspValid) begin
        inflight <= False;
        if (l1.up.rsp.rdata != 32'h1234_5678) begin
          $display("FAIL CascadeTb cold read got %08h", l1.up.rsp.rdata);
          bad <= True;
        end
        st <= 2;
      end
    end else if (st == 2) begin
      // Write 0xDEAD_C0DE to 0x8000_0000 in L1 (write-back)
      Bool send = !inflight;
      l1.up.req(send, RegReq { addr: 32'h8000_0000, write: True, wdata: 32'hDEAD_C0DE, wstrb: 4'hF });
      if (send && l1.up.ready) inflight <= True;
      if (l1.up.rspValid) begin
        inflight <= False;
        st <= 3;
      end
    end else if (st == 3) begin
      // Thrash L1 set 0 with 2 other lines (0x8000_0040, 0x8000_0080) to evict 0x8000_0000 to L2!
      Bool send = !inflight;
      l1.up.req(send, RegReq { addr: 32'h8000_0040, write: False, wdata: 0, wstrb: 0 });
      if (send && l1.up.ready) inflight <= True;
      if (l1.up.rspValid) begin inflight <= False; st <= 4; end
    end else if (st == 4) begin
      Bool send = !inflight;
      l1.up.req(send, RegReq { addr: 32'h8000_0080, write: False, wdata: 0, wstrb: 0 });
      if (send && l1.up.ready) inflight <= True;
      if (l1.up.rspValid) begin inflight <= False; st <= 5; end
    end else if (st == 5) begin
      // Read 0x8000_0000 back: must hit L2 and return DEAD_C0DE (not stale Mem 1234_5678)!
      Bool send = !inflight;
      l1.up.req(send, RegReq { addr: 32'h8000_0000, write: False, wdata: 0, wstrb: 0 });
      if (send && l1.up.ready) inflight <= True;
      if (l1.up.rspValid) begin
        inflight <= False;
        if (l1.up.rsp.rdata != 32'hDEAD_C0DE) begin
          $display("FAIL CascadeTb L2 hit after L1 evict got %08h want DEAD_C0DE", l1.up.rsp.rdata);
          bad <= True;
        end
        st <= 6;
      end
    end else if (st == 6) begin
      // Uncached MMIO write (bit 31 = 0) through L1->L2->L3->Mem: must execute ONCE (memWrites == 1)!
      Bool send = !inflight;
      l1.up.req(send, RegReq { addr: 32'h0000_0010, write: True, wdata: 32'h55AA_1234, wstrb: 4'hF });
      if (send && l1.up.ready) inflight <= True;
      if (l1.up.rspValid) begin
        inflight <= False;
        if (memWrites != 1) begin
          $display("FAIL CascadeTb uncached write executed %0d times want 1", memWrites);
          bad <= True;
        end
        st <= 7;
      end
    end else if (st == 7) begin
      if (bad) $display("FAILED");
      else $display("PASS CascadeTb: L1(PLRU)->L2(LRU,ECC)->L3(PLRU)->StalledMem verified in %0d cycles", cyc);
      $finish(bad ? 1 : 0);
    end
  endrule
endmodule

endpackage
