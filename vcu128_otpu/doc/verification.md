# Проверка комплекта 1G от 14 декабря 2026 года

Начните с [установки](../../HOG_USAGE.md). Выполняйте команды из корня клона.

## Без платы

```bash
./board setup
./board test
(cd vcu128_otpu/doc/evidence/board_endh_20261214 && sha256sum -c SHA256SUMS)
./board download 2b
./board isa 2b
```

Проверено при подготовке комплекта — установка Python 3.13, проверка зависимостей и копии RTL, 27 тестов транспорта и повторного использования контекста без пропусков. На локальных весах Qwen3.5-2B получены [73 байта ответа ISA](evidence/board_endh_20261214/isa2_public.log), совпадающие с [выводом платы](evidence/board_endh_20261214/board2.log). Для четырёх ревизий моделей проверен список файлов через HF dry-run. В Vivado 2024.2.2 проверены создание проекта Hog и обнаружение JTAG. Полный WORKFLOW и программирование новой сборки при упаковке не выполнялись.

## На плате

Следуйте разделам 3–6 [руководства](../../HOG_USAGE.md). Сначала проверьте идентификаторы и калибровку. Для повторения замеров освободите плату от других клиентов и используйте [команды и журнал ENDH](evidence/board_endh_20261214/README.md). Сравните ответы, количество токенов и счётчики ошибок. Для другого битстрима запишите его SHA-256, build ID, частоты и тайминг отдельно.

## Дополнительные стенды RTL

Эти команды для разработки требуют Vivado, Verilator и компилятора C++. При подготовке комплекта они не запускались. Модели IP генерируются локально.

```bash
./board setup --rtl
source /tools/Xilinx/Vivado/2024.2/settings64.sh
export PATH="$PWD/.local/rtl/bin:$PATH"
export PYTHONPATH="$PWD/.local/opentpu"
export OTPU_TARGET="$PWD/vcu128_otpu/target/vcu128_s4.toml"
sim=vcu128_otpu/sim
work=$(mktemp -d)
vivado -mode batch -source "$sim/vivado_ip/generate_models.tcl" -tclargs "$work/models"
python3 "$sim/vivado_ip/prepare_models.py" "$work/models/models.gen/sources_1/ip" "$work/vendor.f"
export OTPU_VIVADO_FILELIST="$work/vendor.f"
vivado -mode batch -source "$sim/vivado_ip/run_control.tcl" -tclargs "$work/control"
HBM_OUT_DIR="$work/hbm" "$sim/hbm/run.sh"
HBM_P2F_OUT="$work/p2" python3 -m pytest -q "$sim/hbm/test_p2_fast.py"
"$sim/thermal/run.sh"
"$sim/eth40/run.sh"
"$sim/eth1g/run_protocol.sh"
```

Каталог eth40 содержит тесты общего протокола. Подробности проверки памяти и TMEM приведены в [описании P2](../sim/p2top/README.md).
