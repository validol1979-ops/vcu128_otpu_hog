# Сборка руководства

Из корня клона запустите `./vcu128_otpu/doc/latex/build.sh`. Нужны XeLaTeX, DejaVu Sans и DejaVu Sans Mono, TikZ, fontspec, fancyhdr, fancyvrb, hyperref и booktabs. Скрипт делает два прохода и проверяет переполнение строк и наличие глифов. Промежуточные файлы находятся в `build/pdf`.

[Руководство](../guide.pdf) собрано из [guide.tex](guide.tex). Для сверки используйте [схему проекта](../design.md), [команды](../../../HOG_USAGE.md) и [журнал испытаний](../evidence/board_endh_20261214/README.md). При изменении замеров обновите также [главную таблицу](../../../README.md).
