# railties.cr — агентские заметки

## Контракт поставки crails (решение от 2026-12-28)

Глобальный бинарник `crails` ставится ТОЛЬКО из дистрибутивного репозитория
[OrelSokolov/crails](https://github.com/OrelSokolov/crails) (`carat install
OrelSokolov/crails`). В этой шарде (`railties_cr`) ключей `binaries:` и
`targets:` нет и появляться не должно — попытка поставить бинарник из
`railties_cr` считается багом (в 0.2.0–0.2.1 так и было, убрано).

- Весь код CLI (`CRails::CLI`, включая watch/build/console) живёт здесь,
  в библиотеке; `src/crails_cli.cr` — библиотечная точка входа, которую
  shim дистрибутива подключает через `require "railties_cr"`.
- carat (`OrelSokolov/carat.cr`) — dev-зависимость только дистрибутива,
  здесь её тоже нет.
- Багфиксы зависимостей (например kqueue/fswatch ENOTTY на macOS) должны
  попадать в апстрим-шарды и обновляться через `shard.lock` здесь И в
  дистрибутиве — локальные правки в копиях `lib/` приложений в поставку
  не попадают.

## Имя бинарника приложения (0.2.4)

CLI собирает/запускает/доставляет бинарник приложения как
`bin/<name>` (имя из `name:` в shard.yml приложения), а не обобщённое
`bin/app` — процесс в ps виден под именем приложения. Единая точка
правды — `CRails::CLI::AppBinary` (src/app_binary.cr): path /
next_path / lkg_path (транзакции watch), фолбэк `bin/app` при
отсутствующем/мусорном манифесте. Потребители: build/watch/server/cli
(routes, middleware, credentials)/assets_tasks/agent_tasks/deploy +
генератор (Procfile и .gitignore пишут `bin/<name>`; воркфлоу для
старых приложений — поправить Procfile руками, watch пересоберёт
бинарник под новым именем сам). Спеки — spec/app_binary_spec.cr.

## Одна копия `crails watch` на приложение (0.2.10)

Второй `crails watch` в том же чекауте пересобирал бы bin/<name>
прямо под работающим сервером (SIGBUS) и умирал на занятом порту. Теперь
Session ДО первой сборки занимает flock на tmp/pids/watch.pid
(CRails::CLI::Watch::Lock, src/watch_lock.cr); занятый — один красный
`ERROR: crails watch is already running in this app (pid N)` и exit 1.

Истина — лок, а не pid: ядро снимает flock при ЛЮБОМ выходе (SIGKILL,
закрытый терминал), stale-состояния не бывает и рецикленный pid не может
сойти за живой вотчер — обе беды проверки «жив ли pid из файла». pid
внутри файла — для людей и скриптов (`cat tmp/pids/watch.pid`). Файл
никогда не удаляется: unlink на выходе гонится с параллельным стартером
(открыл inode → держатель его унинкнул → стартер залочил сироту, а
следующий создал свежий файл — два вотчера); следующий claim делает
truncate. ФС без flock (NFS/SMB) — не «already running»: errno
отличается от EWOULDBLOCK, лок падает мимо гварда (best-effort, как
pidfile сервера). Спеки — spec/watch_lock_spec.cr.

## VirtualFS — ассеты, вшитые в бинарник (0.2.11)

Самодостаточный релиз: `bin/<app> assets:pack` (AssetsCommands: precompile
идемпотентно + brotli-пак tmp/assets.pack) → регенерирует src/embedded_pack.cr
приложения ({{ read_file? }} — байты вшиваются НА КОМПИЛЯЦИИ, nil без пака) →
`crystal build src/app.cr`. Формат пака — PackSource (src/virtual_fs/
pack_source.cr): MAGIC + header JSON [манифест .manifest.json дословно +
files-индекс URL→offset/br_len/raw_len/etag] + brotli-блобы q11.

Runtime (src/virtual_fs.cr): гейт pack_active? = пак вшит И app/assets
на диске НЕТ — дев-чекаут с исходниками пак инертен (staleness-защита).
- Middleware::Static (static.cr) раздаёт /assets/* и public-файлы из
  памяти ПЕРВЫМ: br-запрос — сырой блоб без декомпрессии, identity —
  ленивый decode с мемо; /assets/*-промах — 404 text/plain, не в роутер.
- Резолвер хелперов (compute_asset_path/importmap) — EmbeddedAssetsAssembly
  < Propshaft::Assembly (Application#assets в railties_cr.cr выбирает его
  при активном паке; propshaft_cr НЕ тронут — оверрайд сабклассом).
- Битый header/блоб — fail-soft на диск.
- Вшиваются ТОЛЬКО ассеты и public-файлы; sqlite/storage/рабочие копии —
  данные, не код.

Таски: assets:pack / assets:pack:clean (удаляет пак + регенерирует
nil-заглушку; пересборка выключает встраивание). Пак по умолчанию
tmp/assets.pack, CRAILS_ASSETS_PACK — переопределение. bare-FS CLI без
src/ заглушку не пишет — пак останется файлом.

Зависимость brotli объявлена в shard.yml напрямую (~> 0.3.0): пакер
реквайрит её на компиляции, пропшафтовые теги в этом локе её транзитивно
не дают. Заодно lock приведён к коду: fswatch b77d1386 → 2c08afae
(kqueue-бэкенд «Verified on macOS 26»; старый на macOS падал fcntl
ENOTTY и убивал `crails watch` на старте) и propshaft_cr 0.1.2 → 0.1.5
(пин в shard.yml ~> 0.1.5, 0.2.12: Application#assets с 0.2.9 передаёт
force_dynamic:, которого в 0.1.2 нет — спеки этого не видели, Crystal
компилирует методы по требованию). Спеки — spec/virtual_fs_spec.cr
(roundtrip пакер→источник, гейты, мидлварь).

Регрессия keep-alive Live (transport_keep_alive_resets_live_stream,
spec/live_spec.cr) вошла в 0.2.13 вместе с action_pack.cr 0.2.25
(override Response#reset — сбрасывает @live_stream; до публикации фикса
спека против 0.2.24 была красной: второй Live-ответ на том же
keep-alive соединении уходил пустым).

## Событийный репортэр `CRails.event` (0.2.15, Rails 8.1 Rails.event)

Порт structured event reporting из Rails 8.1: `CRails.event` — это
`ActiveSupport.event_reporter` (`ActiveSupport::EventReporter`, шарда
active_support_cr ≥ 0.1.18, src/event_reporter.cr — там реализация и
спеки). События доставляются синхронно внутри процесса всем подписчикам —
объектам с `#emit(event : ActiveSupport::Event)` (модуль
`ActiveSupport::EventSubscriber`); фильтр по имени — блок
`subscribe(sub) { |e| e.name.starts_with?("user.") }`. Подписчик и есть
адаптер: лог-подписчик, JSON-экспортёр, мост в Rabbit/Redis, записывающий
подписчик как тестовый дубль. Конвенции приложения — как в Rails 8.1
(они НЕ генерируются фреймворком, это convention приложения — проверено
по шаблонам генератора на main и 8-1-stable): `app/subscribers/*.cr` и
`config/initializers/event_subscribers.rb`, который регистрирует
подписчиков; модели/контроллеры/сервисы эмитят
`CRails.event.notify("queue.changed", user_id: user.id)`.

Что делает railties_cr:
- `CRails.event` (railties_cr.cr) — аксессор к репортёру.
- `Application#initialize!` включает `debug_mode` в локальных
  окружениях (development/test) — `CRails.event.debug(...)` молчит в
  production без `with_debug { }`.
- Диспетчер запроса (middleware.cr, рядом с `CurrentAttributes.reset_all`)
  сбрасывает fiber-local контекст событий перед каждым запросом —
  `set_context(request_id:)` не протекает между запросами. Live-экшен
  работает в отдельном фибере: свежий фибер стартует с пустым контекстом,
  при необходимости ему копирует контекст/теги
  `with_context_and_tags` (вызывает action_pack_cr, Live).
- Ошибки подписчиков идут в `ActiveSupport::EventReporter.error_handler`
  (по умолчанию `Log.for("ActiveSupport::EventReporter")` — под сервером
  попадает в глобальный `Log.setup`, как остальные строки).

Спеки — spec/event_spec.cr (идентичность репортёра, доставка из
контроллера, сброс контекста между запросами через IntegrationSession).
Lock: active_support_cr 0.1.8 → 0.1.18 (EventReporter). Реализация — в
active_support.cr (event_reporter_spec.cr, 18 примеров).
