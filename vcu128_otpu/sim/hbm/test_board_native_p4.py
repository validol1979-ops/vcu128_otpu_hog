"""S4 P4: one-slice otpu_board (packed-FP4 MXU, four feeds) with the real P4 channel fabric
(otpu_mem_ch_p4 + otpu_hbm_port LANES / AXI 450), full DRAM vs ISA after the whole kernel.
P2_LIBRARY: the library working copy with the P4 series. P4 0 = the same bench without the MXU's
P4 (P2 MXU on the P4 fabric)."""
import os
import pytest
from test_slice_native import SIM, LIB, rtlsim, exercise_kernel


@pytest.fixture(scope='module', params=[1, 0])
def board_exe(request):
    rtlsim.VFLAGS = ['--binary', '--timing', '-j', '1', '-O1', '-CFLAGS', '-O1', '-Wno-fatal',
                     '-Wno-WIDTHEXPAND', '-Wno-WIDTHTRUNC']
    src = [LIB / 'rtl' / p for p in rtlsim.RTL_SOURCES + ['shell/otpu_afifo.sv', 'shell/otpu_mem_ch.sv',
                                                          'shell/otpu_ctrl.sv', 'shell/otpu_trace.sv',
                                                          'shell/otpu_board.sv']]
    src += [SIM.parents[1] / 'src/hbm/otpu_hbm_port.sv', SIM.parents[1] / 'src/otpu_slr_x2.sv',
            SIM / 'tb_memch_hbm_p4.sv',
            SIM / 'tb_board_native_p4.sv']
    return request.param, rtlsim.build('tb_board_native_p4', src,
                                       {'URAM': int(os.getenv('OTPU_TEST_URAM', '0')), 'P2': request.param})


@pytest.mark.parametrize('fmt', ['fp4', 'int8'])
@pytest.mark.parametrize('n,kb', [(17, 5), (64, 8)])
def test_board_p4_kernel(board_exe, tmp_path, fmt, n, kb):
    exercise_kernel(board_exe, tmp_path, fmt, n, kb, lat=80, stall=40, board=True, runs=2)


@pytest.mark.parametrize('lat,stall', [(40, 0), (400, 40)])
def test_board_p4_latency(board_exe, tmp_path, lat, stall):
    exercise_kernel(board_exe, tmp_path, 'fp4', 33, 7, lat=lat, stall=stall, board=True)


@pytest.mark.parametrize('lat,stall', [(40, 0), (200, 40)])
def test_board_p4_sw_invalidation(board_exe, tmp_path, lat, stall):
    exercise_kernel(board_exe, tmp_path, 'int8', 3, 3, lat=lat, stall=stall, coherence=True, board=True)
