# Проверка фронтенда 1G и MDIO

Фронтенд подключён к RJ45 через DP83867. Протокол моста и управление PHY описаны в [design.md](../../doc/design.md). Здесь раздельно проверяются логика MAC в модели GMII и управление PHY по MDIO.

## Модель управления PHY

Стенд `tb_mdio` моделирует PHY clause 22 и его MMD-регистры. Он проверяет программирование PHY, передачу сброса PCS, доступ к регистрам через AXI-Lite и повторную инициализацию. Запуск из корня проекта:

```bash
mdio_build="$(mktemp -d)"
verilator --binary --timing -Wno-fatal --top-module tb_mdio --Mdir "$mdio_build" \
  vcu128_otpu/sim/eth1g/tb_mdio.sv vcu128_otpu/src/eth1g/vcu128_mdio.sv
"$mdio_build/Vtb_mdio"
```

Для тестов MAC и протокола установите Icarus Verilog и отдельное окружение Python 3.12. Эти тесты используют cocotb 1.x, остальные компонентные стенды используют 2.x.

```bash
python3.12 -m venv .local/eth1g
.local/eth1g/bin/pip install cocotb==1.9.2 cocotb-test cocotbext-eth cocotbext-axi scapy pytest numpy
vcu128_otpu/sim/eth1g/run.sh
vcu128_otpu/sim/eth1g/run_protocol.sh
```
