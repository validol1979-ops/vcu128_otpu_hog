#!/usr/bin/env python
"""

Copyright (c) 2020 Alex Forencich

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

"""

import itertools
import logging
import os
import random
import pytest

import cocotb_test.simulator

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles, with_timeout
from cocotb.regression import TestFactory

from cocotbext.eth import GmiiFrame, GmiiSource, GmiiSink
from cocotbext.axi import AxiStreamBus, AxiStreamSource, AxiStreamSink


class TB:
    def __init__(self, dut):
        self.dut = dut

        self.log = logging.getLogger("cocotb.tb")
        self.log.setLevel(logging.WARNING)

        self._enable_generator_rx = None
        self._enable_generator_tx = None
        self._enable_cr_rx = None
        self._enable_cr_tx = None

        cocotb.start_soon(Clock(dut.logic_clk, float(os.environ.get("LOGIC_PERIOD_NS", "8")), units="ns").start())
        cocotb.start_soon(Clock(dut.rx_clk, 8, units="ns").start())
        cocotb.start_soon(Clock(dut.tx_clk, 8, units="ns").start())

        self.gmii_source = GmiiSource(dut.gmii_rxd, dut.gmii_rx_er, dut.gmii_rx_dv,
            dut.rx_clk, dut.rx_rst, dut.rx_clk_enable, dut.rx_mii_select)
        self.gmii_sink = GmiiSink(dut.gmii_txd, dut.gmii_tx_er, dut.gmii_tx_en,
            dut.tx_clk, dut.tx_rst, dut.tx_clk_enable, dut.tx_mii_select)

        self.axis_source = AxiStreamSource(AxiStreamBus.from_prefix(dut, "tx_axis"), dut.logic_clk, dut.logic_rst)
        self.axis_sink = AxiStreamSink(AxiStreamBus.from_prefix(dut, "rx_axis"), dut.logic_clk, dut.logic_rst)

        for model in (self.gmii_source, self.gmii_sink, self.axis_source, self.axis_sink):
            model.log.setLevel(logging.WARNING)
        self.axis_source.set_pause_generator(itertools.cycle([1, 0, 0, 1]))
        # AXIS8 at125MHz has no spare byte-rate capacity for sustained pauses.
        # Wide AXIS tests exercise backpressure without oversubscribing RX;
        # the explicit overflow test below checks the intended drop behavior.
        if len(dut.rx_axis_tdata) > 8:
            self.axis_sink.set_pause_generator(itertools.cycle([1, 1, 0, 0]))

        dut.rx_clk_enable.setimmediatevalue(1)
        dut.tx_clk_enable.setimmediatevalue(1)
        dut.rx_mii_select.setimmediatevalue(0)
        dut.tx_mii_select.setimmediatevalue(0)
        dut.cfg_ifg.setimmediatevalue(0)
        dut.cfg_tx_enable.setimmediatevalue(0)
        dut.cfg_rx_enable.setimmediatevalue(0)

    async def reset(self):
        self.dut.logic_rst.setimmediatevalue(0)
        self.dut.rx_rst.setimmediatevalue(0)
        self.dut.tx_rst.setimmediatevalue(0)
        for k in range(10):
            await RisingEdge(self.dut.logic_clk)
        self.dut.logic_rst.value = 1
        self.dut.rx_rst.value = 1
        self.dut.tx_rst.value = 1
        for k in range(10):
            await RisingEdge(self.dut.logic_clk)
        self.dut.logic_rst.value = 0
        self.dut.rx_rst.value = 0
        self.dut.tx_rst.value = 0
        for k in range(10):
            await RisingEdge(self.dut.logic_clk)

    def set_enable_generator_rx(self, generator=None):
        if self._enable_cr_rx is not None:
            self._enable_cr_rx.kill()
            self._enable_cr_rx = None

        self._enable_generator_rx = generator

        if self._enable_generator_rx is not None:
            self._enable_cr_rx = cocotb.start_soon(self._run_enable_rx())

    def set_enable_generator_tx(self, generator=None):
        if self._enable_cr_tx is not None:
            self._enable_cr_tx.kill()
            self._enable_cr_tx = None

        self._enable_generator_tx = generator

        if self._enable_generator_tx is not None:
            self._enable_cr_tx = cocotb.start_soon(self._run_enable_tx())

    def clear_enable_generator_rx(self):
        self.set_enable_generator_rx(None)

    def clear_enable_generator_tx(self):
        self.set_enable_generator_tx(None)

    async def _run_enable_rx(self):
        for val in self._enable_generator_rx:
            self.dut.rx_clk_enable.value = val
            await RisingEdge(self.dut.rx_clk)

    async def _run_enable_tx(self):
        for val in self._enable_generator_tx:
            self.dut.tx_clk_enable.value = val
            await RisingEdge(self.dut.tx_clk)


async def run_test_rx(dut, payload_lengths=None, payload_data=None, ifg=12, enable_gen=None, mii_sel=False):

    tb = TB(dut)

    tb.gmii_source.ifg = ifg
    tb.dut.cfg_ifg.value = ifg
    tb.dut.cfg_rx_enable.value = 1
    tb.dut.rx_mii_select.value = mii_sel
    tb.dut.tx_mii_select.value = mii_sel

    if enable_gen is not None:
        tb.set_enable_generator_rx(enable_gen())
        tb.set_enable_generator_tx(enable_gen())

    await tb.reset()

    test_frames = []
    for index, length in enumerate(payload_lengths()):
        data = bytearray(payload_data(length))
        data[:8] = index.to_bytes(8, "little")
        test_frames.append(data)

    for test_data in test_frames:
        test_frame = GmiiFrame.from_payload(test_data)
        await tb.gmii_source.send(test_frame)

    for test_data in test_frames:
        rx_frame = await with_timeout(tb.axis_sink.recv(), 500000, "ns")

        assert rx_frame.tdata == test_data
        assert rx_frame.tuser == 0

    assert tb.axis_sink.empty()

    await RisingEdge(dut.logic_clk)
    await RisingEdge(dut.logic_clk)


async def run_test_tx(dut, payload_lengths=None, payload_data=None, ifg=12, enable_gen=None, mii_sel=False):

    tb = TB(dut)

    tb.gmii_source.ifg = ifg
    tb.dut.cfg_ifg.value = ifg
    tb.dut.cfg_tx_enable.value = 1
    tb.dut.rx_mii_select.value = mii_sel
    tb.dut.tx_mii_select.value = mii_sel

    if enable_gen is not None:
        tb.set_enable_generator_rx(enable_gen())
        tb.set_enable_generator_tx(enable_gen())

    await tb.reset()

    test_frames = []
    for index, length in enumerate(payload_lengths()):
        data = bytearray(payload_data(length))
        data[:8] = index.to_bytes(8, "little")
        test_frames.append(data)

    for test_data in test_frames:
        await tb.axis_source.send(test_data)

    for test_data in test_frames:
        rx_frame = await with_timeout(tb.gmii_sink.recv(), 500000, "ns")

        assert rx_frame.get_payload() == test_data
        assert rx_frame.check_fcs()
        assert rx_frame.error is None

    assert tb.gmii_sink.empty()

    await RisingEdge(dut.logic_clk)
    await RisingEdge(dut.logic_clk)


def size_list():
    return list(range(60, 128)) + [255, 256, 257, 512, 1514, 4095, 4096, 4097, 8191, 8192, 8193, 8254, 8266, 9014] + [60]*10


def incrementing_payload(length):
    return random.Random(0x1C0000 + length).randbytes(length)


def cycle_en():
    return itertools.cycle([0, 0, 0, 1])


async def enabled_tb(dut):
    tb = TB(dut)
    dut.cfg_ifg.value = 12
    dut.cfg_rx_enable.value = 1
    dut.cfg_tx_enable.value = 1
    await tb.reset()
    return tb


async def recover_both(tb, seed):
    payload = random.Random(seed).randbytes(513)
    await tb.gmii_source.send(GmiiFrame.from_payload(payload))
    frame = await with_timeout(tb.axis_sink.recv(), 500000, "ns")
    assert bytes(frame.tdata) == payload and frame.tuser == 0
    await tb.axis_source.send(payload)
    frame = await with_timeout(tb.gmii_sink.recv(), 500000, "ns")
    assert frame.get_payload() == payload and frame.check_fcs() and frame.error is None
    await ClockCycles(tb.dut.logic_clk, 200)
    assert tb.axis_sink.empty() and tb.gmii_sink.empty(), "replayed frame after reset"


async def flush_reset(tb):
    d = tb.dut
    d.logic_rst.value = 1
    d.rx_rst.value = 1
    d.tx_rst.value = 1
    await ClockCycles(d.logic_clk, 12)
    # Discard model queues while reset is asserted; all post-release traffic
    # remains visible to the scoreboard, including an erroneous old replay.
    tb.axis_source.clear()
    tb.gmii_source.clear()
    tb.axis_sink.clear()
    tb.gmii_sink.clear()
    d.logic_rst.value = 0
    d.rx_rst.value = 0
    d.tx_rst.value = 0
    await ClockCycles(d.logic_clk, 24)
    assert tb.axis_sink.empty() and tb.gmii_sink.empty()


async def wait_high(signal, clock):
    for _ in range(100000):
        await RisingEdge(clock)
        if int(signal.value):
            return
    raise AssertionError("no active GMII frame before reset")


async def run_test_bad_fcs_and_tx_poison(dut):
    from cocotbext.axi import AxiStreamFrame
    tb = await enabled_tb(dut)
    counters = {name: 0 for name in ("rx_error_bad_fcs", "rx_fifo_bad_frame", "tx_fifo_bad_frame")}

    async def observe():
        while True:
            await RisingEdge(dut.logic_clk)
            for name in counters:
                counters[name] += int(getattr(dut, name).value)

    observer = cocotb.start_soon(observe())
    bad = GmiiFrame.from_payload(random.Random(431).randbytes(255))
    bad.data[-1] ^= 1
    assert not bad.check_fcs()
    await tb.gmii_source.send(bad)
    good = random.Random(432).randbytes(257)
    await tb.gmii_source.send(GmiiFrame.from_payload(good))
    received = await with_timeout(tb.axis_sink.recv(), 500000, "ns")
    assert bytes(received.tdata) == good and received.tuser == 0
    await tb.axis_source.send(AxiStreamFrame(bytes(255), tuser=1))
    await tb.axis_source.send(good)
    received = await with_timeout(tb.gmii_sink.recv(), 500000, "ns")
    assert received.get_payload() == good and received.check_fcs()
    await ClockCycles(dut.logic_clk, 200)
    assert tb.axis_sink.empty() and tb.gmii_sink.empty()
    observer.kill()
    assert all(count == 1 for count in counters.values()), counters


async def run_test_reset_partial_rx(dut):
    tb = await enabled_tb(dut)
    await tb.gmii_source.send(GmiiFrame.from_payload(random.Random(433).randbytes(9014)))
    await wait_high(dut.gmii_rx_dv, dut.rx_clk)
    await ClockCycles(dut.rx_clk, 64)
    assert int(dut.gmii_rx_dv.value), "RX reset was not inside the frame"
    await flush_reset(tb)
    await recover_both(tb, 434)


async def run_test_reset_partial_tx(dut):
    tb = await enabled_tb(dut)
    await tb.axis_source.send(random.Random(435).randbytes(9014))
    await wait_high(dut.gmii_tx_en, dut.tx_clk)
    await ClockCycles(dut.tx_clk, 64)
    assert int(dut.gmii_tx_en.value), "TX reset was not inside the frame"
    await flush_reset(tb)
    await recover_both(tb, 436)


async def run_test_rx_overflow_drops_complete_frames(dut):
    tb = await enabled_tb(dut)
    tb.axis_sink.clear_pause_generator()
    tb.axis_sink.pause = True
    await ClockCycles(dut.logic_clk, 2)
    count = [0]

    async def observe():
        while True:
            await RisingEdge(dut.logic_clk)
            count[0] += int(dut.rx_fifo_overflow.value)

    observer = cocotb.start_soon(observe())
    frames = [random.Random(440+i).randbytes(9014) for i in range(3)]
    for frame in frames:
        await tb.gmii_source.send(GmiiFrame.from_payload(frame))
    await with_timeout(tb.gmii_source.wait(), 500000, "ns")
    await ClockCycles(dut.logic_clk, 60)
    assert count[0] >= 1, "no overflow event with three9KiB frames in16KiB FIFO"
    tb.axis_sink.pause = False
    received = await with_timeout(tb.axis_sink.recv(), 500000, "ns")
    assert bytes(received.tdata) == frames[0] and received.tuser == 0
    await ClockCycles(dut.logic_clk, 20000)
    assert tb.axis_sink.empty(), "partial/extra frame escaped the overflow drop"
    observer.kill()
    await recover_both(tb, 443)


if cocotb.SIM_NAME:

    for test in [run_test_rx, run_test_tx]:

        factory = TestFactory(test)
        factory.add_option("payload_lengths", [size_list])
        factory.add_option("payload_data", [incrementing_payload])
        factory.add_option("ifg", [12])
        factory.add_option("enable_gen", [None, cycle_en])
        factory.add_option("mii_sel", [False])
        factory.generate_tests()

    for test in (run_test_bad_fcs_and_tx_poison, run_test_reset_partial_rx,
                 run_test_reset_partial_tx, run_test_rx_overflow_drops_complete_frames):
        globals()[test.__name__] = cocotb.test()(test)


# cocotb-test

tests_dir = os.path.abspath(os.path.dirname(__file__))
rtl_dir = os.path.abspath(os.path.join(tests_dir, "..", "..", "src", "lib", "verilog-ethernet", "rtl"))
lib_dir = os.path.abspath(os.path.join(rtl_dir, '..', 'lib'))
axis_rtl_dir = os.path.abspath(os.path.join(tests_dir, "..", "..", "src", "lib", "verilog-axis", "rtl"))


@pytest.mark.parametrize("axis_data_width", [8, 256])
@pytest.mark.parametrize("logic_period_ns", [6.4, 8.0])
def test_eth_mac_1g_fifo(request, axis_data_width, logic_period_ns):
    dut = "eth_mac_1g_fifo"
    module = os.path.splitext(os.path.basename(__file__))[0]
    toplevel = dut

    verilog_sources = [
        os.path.join(rtl_dir, f"{dut}.v"),
        os.path.join(rtl_dir, "eth_mac_1g.v"),
        os.path.join(rtl_dir, "axis_gmii_rx.v"),
        os.path.join(rtl_dir, "axis_gmii_tx.v"),
        os.path.join(rtl_dir, "lfsr.v"),
        os.path.join(axis_rtl_dir, "axis_adapter.v"),
        os.path.join(axis_rtl_dir, "axis_async_fifo.v"),
        os.path.join(axis_rtl_dir, "axis_async_fifo_adapter.v"),
    ]

    parameters = {}

    parameters['AXIS_DATA_WIDTH'] = axis_data_width
    parameters['AXIS_KEEP_ENABLE'] = int(parameters['AXIS_DATA_WIDTH'] > 8)
    parameters['AXIS_KEEP_WIDTH'] = parameters['AXIS_DATA_WIDTH'] // 8
    parameters['ENABLE_PADDING'] = 1
    parameters['MIN_FRAME_LENGTH'] = 64
    parameters['TX_FIFO_DEPTH'] = 16384
    parameters['TX_FRAME_FIFO'] = 1
    parameters['TX_DROP_OVERSIZE_FRAME'] = parameters['TX_FRAME_FIFO']
    parameters['TX_DROP_BAD_FRAME'] = parameters['TX_DROP_OVERSIZE_FRAME']
    parameters['TX_DROP_WHEN_FULL'] = 0
    parameters['RX_FIFO_DEPTH'] = 16384
    parameters['RX_FRAME_FIFO'] = 1
    parameters['RX_DROP_OVERSIZE_FRAME'] = parameters['RX_FRAME_FIFO']
    parameters['RX_DROP_BAD_FRAME'] = parameters['RX_DROP_OVERSIZE_FRAME']
    parameters['RX_DROP_WHEN_FULL'] = parameters['RX_DROP_OVERSIZE_FRAME']

    extra_env = {f'PARAM_{k}': str(v) for k, v in parameters.items()}

    extra_env["LOGIC_PERIOD_NS"] = str(logic_period_ns)

    sim_build = os.path.join(tests_dir, "out",
        request.node.name.replace('[', '-').replace(']', ''))

    cocotb_test.simulator.run(
        python_search=[tests_dir],
        verilog_sources=verilog_sources,
        toplevel=toplevel,
        module=module,
        parameters=parameters,
        sim_build=sim_build,
        simulator="icarus",
        extra_env=extra_env,
    )
