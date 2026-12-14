# Компоненты и происхождение исходников

- [FeSens/openTPU](https://github.com/FeSens/openTPU/tree/f237dab2f196855a59a083b1454786df8f01291f) — [Apache 2.0](env/LICENSE.openTPU). В [копии RTL](vcu128_otpu/src/otpu-fesens) учтены изменения контроллеров памяти, очередей, арифметических блоков и интерфейсов для VCU128. [35 патчей](env/opentpu-patches) воспроизводят изменённые RTL и Python из этой базы. В [UPSTREAM.json](vcu128_otpu/src/otpu-fesens/UPSTREAM.json) сохранены идентификаторы исходной серии. Здесь опубликованы только содержательные diff без почтовых заголовков, поэтому контрольные суммы файлов патчей отличаются. Установщик сравнивает результат по содержимому RTL.
- [Hog](https://github.com/hog-cern/Hog/tree/db7af4f48fb6e143d864b73d0638d8a54faaad4b) — Apache 2.0. Git устанавливает его как сабмодуль.
- [verilog-ethernet](https://github.com/alexforencich/verilog-ethernet), [verilog-axi](https://github.com/alexforencich/verilog-axi) и [verilog-axis](https://github.com/alexforencich/verilog-axis) — MIT. Уведомления об авторских правах сохранены в [дереве библиотек](vcu128_otpu/src/lib).
- В репозитории находятся конфигурации IP для AMD Vivado. Сами инструменты и модели симуляции устанавливаются отдельно. Зависимости Python перечислены в [env](env).
- Веса не включены. Условия доступа и использования указаны на страницах [2B](https://huggingface.co/Qwen/Qwen3.5-2B), [4B](https://huggingface.co/Qwen/Qwen3.5-4B), [9B](https://huggingface.co/Qwen/Qwen3.5-9B), [Gemma](https://huggingface.co/google/gemma-4-E4B-it). Ревизии для загрузки закреплены в [board](board).

Отдельная лицензия на собственные исходники интеграции VCU128 в этой версии не указана.
