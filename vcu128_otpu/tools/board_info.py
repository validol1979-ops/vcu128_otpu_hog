"""Read the 1G control plane without taking ownership of an active run."""
from opentpu.host.board import Board, device_config
from otpu_eth import BOARD_IP, EthTransport


def check(info, counters):
    cfg = info["cfg"]
    if not cfg or cfg.get("hash") != 0xf83fc219 or device_config(info).S != 4:
        raise SystemExit("Expected S4 hash f83fc219. Check the loaded bitstream.")
    if info["core_khz"] != 200000:
        raise SystemExit("Expected 200 MHz. Check the target and bitstream.")
    if not info["calibrated"] or info["running"]:
        raise SystemExit("HBM not calibrated or another program is running.")
    for key in ("rx_bad", "rx_overflow", "axi_err"):
        if counters[key]:
            print(f"Warning: cumulative {key}={counters[key]}")


def main():
    t = EthTransport(BOARD_IP, lock=True)
    try:
        board = Board(t, lock=False, calibrate=False)
        info = board.info()
        counters = t.eth_info()
        print(f"VCU128 {BOARD_IP}:20308  build={info['build_id']!r}  core_khz={info['core_khz']}"
              f"  calibration={info['calib']}  T={info['temp_c']} C")
        check(info, counters)
        print(f"S4 hash=f83fc219 build=0x{info['build_id']:07x} "
              f"rx_bad={counters['rx_bad']} rx_overflow={counters['rx_overflow']} "
              f"axi_err={counters['axi_err']}")
    finally:
        t.close()


if __name__ == "__main__":
    main()
