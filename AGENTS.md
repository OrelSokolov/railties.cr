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
