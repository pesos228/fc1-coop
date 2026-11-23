# FC1 Co-op

**EN** · [RU](#русский)

Campaign co-op for Far Cry 1 (2004) in the spirit of Sven Co-op and Synergy: the original 20 levels, together with friends over the network, looking like vanilla.

> **Status: work in progress, nothing for players yet.** The first release comes when the first chapter is fully playable by two.

| Two players in the campaign (Fort) | Co-op menu | Find game |
|---|---|---|
| ![Two players in Fort](docs/screenshots/coop-ingame.jpg) | ![The Co-op screen](docs/screenshots/coop-menu.jpg) | ![Find game](docs/screenshots/coop-find.jpg) |

<sub>Find game shows example rows; the real list comes from Steam.</sub>

## Features

**Starting and joining**
- Everything is in the game's own menu, no launcher. Main menu → Co-op starts a game: a map or a save, difficulty, how many players to wait for, player limit, who may join, password, server name.
- Find game lists servers on the Internet, Friends and LAN tabs, with ping and filters (map, difficulty, free slots, password). Friends join through Steam with no port forwarding. LAN search covers every network adapter, VPNs such as ZeroTier included. Join by IP is there too, and the host's Esc menu shows all its addresses and the port.
- Your name is your Steam name. A player with another version of the mod is turned away with both versions shown.
- Install is one folder in the game's `Mods`.
- Controls work with any keyboard layout, not only English.

**Playing the campaign together**
- The original maps with the single-player rules: checkpoints, saves, cutscenes, scripted events. Enemies notice, wake up and fight each player the same way, and every player has their own danger meter. Canvas walls (tents, camo-covered shelters) hide you from enemies, as leaves do.
- Death: "Press Mouse 1 to respawn" at the last checkpoint with its loadout, then 5 s of spawn protection.
- Each player keeps their own loadout between maps, after a reconnect and in saves. Keys, mission items and explosives are not lost when you die. Weapons and items lying on the map can be taken once by every player (on Training both get the Desert Eagle and the binoculars).
- Level end in the spirit of Synergy: the exit becomes a visible zone. Players who reach it wait there safe, with a countdown, and the map changes when more than half of the living players are in or the timer (120 s) runs out.
- The map intro waits for everyone. Cutscenes play for all, and skipping one is a vote (the skip key), with the count and cards showing who voted.
- A player who joins late sees the same world: running cutscenes, helicopters and boats in flight, crews in their seats, enemies' lines and cries.
- The name and health of the player under your crosshair.

**Talking and voting**
- Push-to-talk voice chat over Steam (K by default); the speaker is shown with their Steam avatar.
- Esc → Call a vote: kick, ban, change map, answered with F3 / F4. The host can change the map straight away.
- The Esc menu shows the map and the players with their Steam avatars. Players joining and leaving are announced.

**Settings** (Options → Video → Advanced Options → More Options)
- Field of view up to 175, per player, with the horizontal angle shown (for 21:9 screens).
- View distance up to "Maximum": objects, grass and ground detail drawn farther.

## Base and credits

- A fork of [FarCryCoop](https://github.com/Bantila/FarCryCoop) by Bantila (MIT): a Lua pack (game type `COOP`) plus an ASI plugin hooking `CryGame.dll` 1.4 (its separate launcher is gone: everything is in the game's menu). Its code is in `games/far-cry/`, its research log in [games/far-cry/NOTES.md](games/far-cry/NOTES.md), the base's install and console notes in the [upstream README](https://github.com/Bantila/FarCryCoop#readme).
- Contest Island: Invasion (Mixer, Garcy, Garbitos): studied as an example of a Lua co-op mod.
- Method: the [coop-anything](https://github.com/cranebeaker/coop-anything) playbook.

## What is ours

- **Test harness** (`tools/harness`, Go): starts a listen server and N clients on one PC, drives them through an in-game Lua agent (`scripts/harness/agent.lua`), diffs the server's and clients' entity snapshots (desync detector), catches crashes, error dialogs and hangs, takes minidumps and screenshots. Scenarios are in `tests/`.
- **Fixes to the base** (in `main`): helicopters sync at once and finish their setup on the client, the map intro waits for all players, weapons dropped by AI appear at the body, level pickups do not fall through the floor in MP, the loadout carries over between maps as in single player and is kept per player (reconnects, saves).
- **Install is one folder:** `FarCryCoop` dropped into the game's `Mods` folder, started with `-MOD:FarCryCoop`; the mod's own `CryGame.dll` loads the game's and hooks it, nothing goes into the game's `Bin32`. A test build is packed after every push to `main` (`.github/workflows/package.yml`, [TEST-BUILD.md](games/far-cry/release/TEST-BUILD.md)).
- Logs, in Russian: [docs/findings.md](docs/findings.md) (findings and measurements), [docs/maps.md](docs/maps.md) (status of the 20 maps), [docs/changelog.md](docs/changelog.md) (session log).

## Running the tests

Needs: Far Cry 1.4 from Steam (Steam running), Go, MSVC 2019 Build Tools (x86).

```
tools\fcc\build-asi.cmd
cd tools && set GOARCH=386 && go build -o bin/harness.exe ./harness && cd ..
tools\bin\harness.exe test tests\training-basic.txt
```

Details: [tools/harness/README.md](tools/harness/README.md).

## License

FarCryCoop's code is [MIT](LICENSE). The license of our own code will be chosen before the first release. Code based on the Mod SDK 1.4 is distributed only for free, under the SDK license. `steam_api.dll` is Valve's Steamworks redistributable. Far Cry is a trademark of Crytek / Ubisoft; this is a fan project, not affiliated with them. You need your own copy of the game.

---

## Русский

Кооп кампании Far Cry 1 (2004) в духе Sven Co-op и Synergy: оригинальные 20 карт, вместе с друзьями по сети, внешне как ванила.

> **Статус: в разработке, для игроков пока ничего нет.** Первый релиз — когда первая глава будет полностью проходима вдвоём.

Скриншоты — в начале страницы: двое на карте кампании (Fort), экран Co-op, Find game (строки списка там для примера).

### Возможности

**Запуск и подключение**
- Всё в меню игры, без лаунчера. Главное меню → Co-op запускает игру: карта или сохранение, сложность, сколько ждать игроков, лимит, кто может войти, пароль, имя сервера.
- Find game показывает серверы на вкладках Internet, Friends и LAN, с пингом и фильтрами (карта, сложность, свободные места, пароль). Друзья заходят через Steam без проброса портов. Поиск по LAN идёт по всем сетевым адаптерам, включая VPN вроде ZeroTier. Есть и вход по IP: меню Esc у хоста показывает все его адреса и порт.
- Ник — имя в Steam. Игрока с другой версией мода не пускает и показывает обе версии.
- Установка — одна папка в `Mods` игры.
- Управление работает при любой раскладке клавиатуры, не только английской.

**Кампания вместе**
- Оригинальные карты по правилам одиночной игры: чекпоинты, сохранения, катсцены, скриптовые события. Враги замечают, просыпаются и воюют с каждым игроком одинаково, индикатор опасности у каждого свой. Сквозь тканевые стены (палатки, ангары под камуфляжной тканью) враги не видят — как сквозь листву.
- Смерть: «Press Mouse 1 to respawn» — возрождение на последнем чекпоинте с его снаряжением, потом 5 с неуязвимости.
- Снаряжение у каждого своё и переносится между картами, после переподключения и в сохранениях. Ключи, миссионные предметы и взрывчатка после смерти не теряются. Оружие и предметы, лежащие на карте, может взять каждый игрок по разу (на Training Desert Eagle и бинокль достаются обоим).
- Конец карты в духе Synergy: выход становится видимой зоной. Дошедшие ждут в ней в безопасности, идёт отсчёт; карта меняется, когда в зоне больше половины живых или кончился таймер (120 с).
- Вступление карты ждёт всех. Катсцены идут у всех, пропуск — голосованием (клавиша пропуска), со счётчиком и карточками проголосовавших.
- Опоздавший видит тот же мир: идущие катсцены, вертолёты и лодки в движении, экипажи на местах, реплики и крики врагов.
- Ник и здоровье игрока под прицелом.

**Голос и голосования**
- Голосовой чат push-to-talk через Steam (K по умолчанию); говорящий показан с аватаркой Steam.
- Esc → Call a vote: кик, бан, смена карты, ответ F3 / F4. Хост может сменить карту сразу.
- В меню Esc — карта и игроки с аватарками Steam. Вход и выход игроков объявляются.

**Настройки** (Options → Video → Advanced Options → More Options)
- Угол обзора до 175, у каждого свой, с углом по горизонтали (для экранов 21:9).
- Дальность прорисовки до «Maximum»: объекты, трава и детали земли видны дальше.

### Основа и благодарности

- Проект — форк [FarCryCoop](https://github.com/Bantila/FarCryCoop) (Bantila, MIT): Lua-пак (game type `COOP`) + ASI-плагин с хуками `CryGame.dll` 1.4 (их отдельный лаунчер убран: всё есть в меню игры). Их код лежит в `games/far-cry/`, их технический журнал — [games/far-cry/NOTES.md](games/far-cry/NOTES.md), инструкции по установке и консоли базы — в [README апстрима](https://github.com/Bantila/FarCryCoop#readme).
- Contest Island: Invasion (Mixer, Garcy, Garbitos) — изучен как пример кооп-мода на Lua.
- Метод — плейбук [coop-anything](https://github.com/cranebeaker/coop-anything).

### Что здесь своего

- **Харнес** (`tools/harness`, Go): запускает listen-сервер и N клиентов на одном ПК, управляет ими через Lua-агента в игре (`scripts/harness/agent.lua`), сравнивает снапшоты сущностей сервера и клиентов (детектор десинка), ловит крэши, диалоги ошибок и зависания, снимает минидампы и скриншоты. Сценарии-тесты в `tests/`.
- **Фиксы базы** (в `main`): вертолёты синхронизируются сразу и доинициализируются у клиента, интро карты ждёт всех игроков, выпавшее у ИИ оружие появляется у трупа, пикапы уровня не проваливаются в MP, снаряжение переносится между картами как в одиночной игре и хранится по ключу игрока (переподключение, сейвы).
- **Установка — одна папка:** `FarCryCoop` в папку `Mods` игры, запуск с `-MOD:FarCryCoop`; своя `CryGame.dll` мода подгружает игровую и ставит хуки, в `Bin32` игры ничего не кладётся. Тестовая сборка собирается после каждого пуша в `main` (`.github/workflows/package.yml`, [TEST-BUILD.ru.md](games/far-cry/release/TEST-BUILD.ru.md)).
- Журналы: [docs/findings.md](docs/findings.md) (находки и замеры), [docs/maps.md](docs/maps.md) (статус 20 карт), [docs/changelog.md](docs/changelog.md) (журнал сессий).

### Как прогнать тесты

Нужны: Far Cry 1.4 из Steam (Steam запущен), Go, MSVC 2019 Build Tools (x86). Команды — те же, что выше; подробности — [tools/harness/README.md](tools/harness/README.md).

### Лицензия

Код FarCryCoop — [MIT](LICENSE). Лицензия на наш код будет выбрана до первого релиза. Код на базе Mod SDK 1.4 распространяется только бесплатно, по лицензии SDK. `steam_api.dll` — редистрибутив Steamworks от Valve. Far Cry — торговая марка Crytek / Ubisoft; это фанатский проект, не связанный с ними. Нужна своя копия игры.
