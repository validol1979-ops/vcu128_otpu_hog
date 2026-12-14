"""GMII1G -> unmodified packet bridge -> S4 packet bridge AXI ports -> RAM models.

No PCS/GTY, physical HBM, independent resets or board performance is modeled.
The wrapper is generated from the actual tb_eth40 interface without changing it.
"""
from pathlib import Path
import itertools
import json
import logging
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, with_timeout
import cocotb_test.simulator
from cocotbext.axi import AxiBus, AxiLiteBus, AxiRam, AxiLiteRam
from cocotbext.eth import GmiiFrame, GmiiSource, GmiiSink
from scapy.layers.l2 import Ether, ARP

HERE = Path(__file__).resolve().parent
ETH40 = HERE.parent / "eth40"
SRC = HERE.parents[1] / "src"
sys.path.insert(0, str(ETH40))
import eth40_tb as T


class WireTB(T.TB):
    def __init__(self, dut, seed=1, axi_pause=0.3):
        self.dut, self.nc = dut, 8
        self.rng = random.Random(seed)
        self.log = logging.getLogger("cocotb.tb")
        cocotb.start_soon(Clock(dut.clk, 8, units="ns").start())
        cocotb.start_soon(Clock(dut.gmii_clk, 8, units="ns").start())
        self.src = GmiiSource(dut.gmii_rxd, dut.gmii_rx_er, dut.gmii_rx_dv,
                              dut.gmii_clk, dut.rst)
        self.sink = GmiiSink(dut.gmii_txd, dut.gmii_tx_er, dut.gmii_tx_en,
                            dut.gmii_clk, dut.rst)
        self.src.ifg = 12
        self.ram = [AxiRam(AxiBus.from_prefix(dut, f"m{j}"), dut.clk,
                           dut.rst, size=1 << 29) for j in range(8)]
        self.regs = AxiLiteRam(AxiLiteBus.from_prefix(dut, "r"), dut.clk,
                               dut.rst, size=1 << 20)
        for ram in self.ram:
            for channel in (ram.write_if.aw_channel, ram.write_if.w_channel,
                            ram.write_if.b_channel, ram.read_if.ar_channel,
                            ram.read_if.r_channel):
                channel.set_pause_generator(T.pause_gen(axi_pause, random.Random(self.rng.random())))
        for name in list(logging.Logger.manager.loggerDict):
            if name.startswith("cocotb.tb_eth1g"):
                logging.getLogger(name).setLevel(logging.WARNING)
        self.seq = itertools.count(self.rng.getrandbits(31))
        self.axil_writes, self.cycle = 0, 0
        dut.link_stat.value = 1
        cocotb.start_soon(self._count())

    async def send(self, frame, bad=False):
        f = GmiiFrame.from_payload(frame)
        if bad:
            f.data[-1] ^= 1
        await self.src.send(f)

    async def recv(self, cycles=100000):
        f = await with_timeout(self.sink.recv(), cycles * 8, "ns")
        assert f.check_fcs() and f.error is None, "invalid GMII TX FCS/error"
        return bytes(f.get_payload())

    async def quiet(self, cycles=20000):
        await with_timeout(self.src.wait(), 1000000, "ns")
        await ClockCycles(self.dut.clk, cycles)
        assert self.sink.empty(), "unexpected GMII response"


@cocotb.test()
async def protocol_arp_registers_crc(dut):
    tb = WireTB(dut)
    await tb.reset()
    await tb.send(T.arp_frame(T.BOARD_IP))
    reply = Ether(await tb.recv())
    assert reply.dst == T.PC_MAC and reply.src == T.BOARD_MAC
    assert reply[ARP].op == 2 and reply[ARP].psrc == T.BOARD_IP
    r = await tb.regs_batch([T.P.op_write(0x100, 0x1234abcd), T.P.op_read(0x100)])
    assert r.st == T.P.ST_OK and r.words()[-1] == 0x1234abcd
    before = tb.ram[0].read(0, 64)
    await tb.send(tb.w_req(tb.next_seq(), 0, 0, bytes([0x97]) * 64), bad=True)
    await tb.quiet()
    assert tb.ram[0].read(0, 64) == before
    await tb.mem_write(0, 0, random.Random(33).randbytes(8192))
    r = await tb.eth_counters()
    assert r["arp_req"] == 1 and r["arp_tx"] == 1


@cocotb.test()
async def protocol_all_s4_channels_jumbo(dut):
    tb = WireTB(dut, seed=21, axi_pause=0.45)
    await tb.reset()
    rng = random.Random(22)
    for channel in range(8):
        # Cross the4KiB boundary in every channel and verify bytes both ways.
        data = channel.to_bytes(8, "little") + rng.randbytes(8184)
        await tb.mem_write(channel, 4032, data)
        assert tb.ram[channel].read(4032, len(data)) == data
        received, _ = await tb.mem_read(channel, 4032, len(data))
        assert received == data, channel
    for channel in range(8):
        assert tb.ram[channel].read(4032, 8) == channel.to_bytes(8, "little")


@cocotb.test()
async def protocol_slow_wire_tx_backpressure(dut):
    tb = WireTB(dut, seed=41, axi_pause=0.4)
    await tb.reset()
    data = random.Random(42).randbytes(131072)
    tb.ram[7].write(0x10000, data)
    got, cycles = await tb.mem_read(7, 0x10000, len(data), fsz=8192, req=65536)
    assert got == data
    # Hardware packets/FIFOs are fast, but GMII must serialize at1Gb/s.
    payload_MB_s = len(data) / (cycles * 8e-9) / 1e6
    assert 50 < payload_MB_s < 125, payload_MB_s
    result = {"payload_bytes": len(data), "logic_cycles": cycles,
              "modeled_payload_MB_s": payload_MB_s,
              "scope": "simulation only, not board/decode performance"}
    (HERE / "out/protocol/model_rate.json").write_text(json.dumps(result, indent=2) + "\n")
    await tb.regs_batch([T.P.op_write(0x104, 0x76543210), T.P.op_read(0x104)])


def make_wrapper(out):
    header = (ETH40 / "tb_eth40.sv").read_text().split(");", 1)[0] + ");\n"
    old = """    input  logic [255:0] rx_tdata, input logic [31:0] rx_tkeep, input logic rx_tvalid,
    input  logic         rx_tlast, input logic rx_tuser,
    output logic [255:0] tx_tdata, output logic [31:0] tx_tkeep, output logic tx_tvalid,
    output logic         tx_tlast, output logic tx_tuser, input logic tx_tready,
"""
    assert header.count(old) == 1
    new = """    input logic gmii_clk,
    input logic [7:0] gmii_rxd, input logic gmii_rx_dv, gmii_rx_er,
    output logic [7:0] gmii_txd, output logic gmii_tx_en, gmii_tx_er,
"""
    header = header.replace("module tb_eth40", "module tb_eth1g").replace(old, new)
    body = """
wire [255:0] rx_tdata, tx_tdata;
wire [31:0] rx_tkeep, tx_tkeep;
wire rx_tvalid,rx_tlast,rx_tuser,tx_tvalid,tx_tlast,tx_tuser,tx_tready;
eth_mac_1g_fifo #(.AXIS_DATA_WIDTH(256),.TX_FIFO_DEPTH(16384),.RX_FIFO_DEPTH(16384)) u_mac (
 .rx_clk(gmii_clk),.rx_rst(rst),.tx_clk(gmii_clk),.tx_rst(rst),.logic_clk(clk),.logic_rst(rst),
 .tx_axis_tdata(tx_tdata),.tx_axis_tkeep(tx_tkeep),.tx_axis_tvalid(tx_tvalid),
 .tx_axis_tready(tx_tready),.tx_axis_tlast(tx_tlast),.tx_axis_tuser(tx_tuser),
 .rx_axis_tdata(rx_tdata),.rx_axis_tkeep(rx_tkeep),.rx_axis_tvalid(rx_tvalid),
 .rx_axis_tready(1'b1),.rx_axis_tlast(rx_tlast),.rx_axis_tuser(rx_tuser),
 .gmii_rxd(gmii_rxd),.gmii_rx_dv(gmii_rx_dv),.gmii_rx_er(gmii_rx_er),
 .gmii_txd(gmii_txd),.gmii_tx_en(gmii_tx_en),.gmii_tx_er(gmii_tx_er),
 .rx_clk_enable(1'b1),.tx_clk_enable(1'b1),.rx_mii_select(1'b0),.tx_mii_select(1'b0),
 .cfg_ifg(8'd12),.cfg_tx_enable(1'b1),.cfg_rx_enable(1'b1));
tb_eth40 #(.NC(NC)) u_protocol (.*);
endmodule
"""
    wrapper = out / "tb_eth1g.sv"
    wrapper.write_text("// Generated test wrapper; source interface: sim/eth40/tb_eth40.sv\n" + header + body)
    return wrapper


def test_1g_protocol():
    out = HERE / "out/protocol"
    out.mkdir(parents=True, exist_ok=True)
    wrapper = make_wrapper(out)
    sources = [SRC / "eth40/eth40_pkg.sv"]
    sources += [SRC / "lib/verilog-axis/rtl" / f for f in
                ("axis_fifo.v", "axis_register.v", "axis_adapter.v", "axis_async_fifo.v", "axis_async_fifo_adapter.v")]
    sources += [SRC / "lib/verilog-ethernet/rtl" / f for f in
                ("eth_mac_1g_fifo.v", "eth_mac_1g.v", "axis_gmii_rx.v", "axis_gmii_tx.v", "lfsr.v")]
    sources += [SRC / "lib/verilog-axi/rtl" / f for f in ("axi_register.v", "axi_register_rd.v", "axi_register_wr.v")]
    sources += [SRC / f for f in ("vcu128_xreg.sv",)]
    sources += [SRC / "eth40" / f for f in ("eth40_fifo.sv", "eth40_rx_filter.sv", "eth40_arp_rx.sv", "eth40_tx_mux.sv",
                "eth40_disp.sv", "eth40_wr.sv", "eth40_rd.sv", "eth40_regx.sv", "eth40_ctl_tx.sv",
                "eth40_regs.sv", "otpu_eth_bridge.sv")]
    sources += [ETH40 / "tb_eth40.sv", wrapper]
    models = os.getenv("OTPU_VIVADO_FILELIST")
    ip_flags = ["-f", str(Path(models).resolve()), "--timing", "--no-public-flat-rw", "--public-depth", "1"] if models else []
    cocotb_test.simulator.run(simulator="verilator", verilog_sources=[str(p) for p in sources],
        toplevel="tb_eth1g", module="test_protocol", python_search=[str(HERE), str(ETH40)],
        parameters={"NC":8},
        sim_build=str(out), timescale="1ns/1ps", make_args=["-j2"],
        compile_args=[*ip_flags, "-Wno-fatal", "-Wno-WIDTH", "-Wno-TIMESCALEMOD"],
        extra_env={"PYTHONPATH":str(HERE)+":"+str(ETH40)+":"+os.environ.get("PYTHONPATH", "")})
