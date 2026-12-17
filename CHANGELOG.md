# Changelog

All notable changes to GnomeHunter are documented here.
Format based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

The GitHub Actions release workflow reads the section matching the release tag
(e.g. tag `v2.5.0` → section `## [2.5.0]`) and uploads it to CurseForge as the
changelog for that file. Keep the header format exactly as `## [X.Y.Z] - YYYY-MM-DD`.

## [2.11.0] - 2026-12-13

### Added
- **Nova aba "Stats" na UI** (ao lado de Semanal/Geral/Evento) com breakdowns visuais do seu killLog local:
  - **3 cards no topo**: total de kills, players únicos abatidos, pontos totais.
  - **Top 3 raças** (excluindo Gnome, por ser o alvo óbvio) com medalhas ouro/prata/bronze.
  - **Top 3 classes** mais abatidas (Warrior, Mage, Priest, etc.) com nomes em PT.
  - **Top 3 guilds inimigas** — contagem de kills por guild do alvo.
  - **Toggle Meu|Guild** no topo direito do painel. "Meu" (dados locais) é default e está funcional. "Guild" fica desabilitado com tooltip "em breve" — Fase 2 vai adicionar sync agregado entre clientes.
- **Guild do alvo agora é persistida em `GnomeHunterDB.killLog[i].guild`**. Kills anteriores (v2.10.x e antes) não tinham esse campo, então o Top 3 Guilds só reflete kills feitos a partir desta versão.

### Changed
- `rankView` aceita os valores `week|all|event|stats` (antes só `week|all` eram aceitos, então uma seleção de `stats` sobreviveria a `/reload`).
- Adiciona `BuildStatsReport(log, opts)` como função reutilizável — usada tanto pela aba Stats quanto pelo `/gnomo stats` no futuro (slash ainda calcula tudo inline; migração opcional).

### UI
- **Janela do addon 15% maior** (`SetScale(1.15)`) pra melhor leitura dos cards e listas.
- **Badge do estado do evento e botões `+ Novo` / `Cancelar` agora só aparecem na aba Evento** — antes, um evento cancelado mostrava o badge "CANCELADO" nas outras abas e empurrava o botão `+ Novo` pra fora do frame. Fix do overflow horizontal causado pela adição da tab Stats.

### Tests
- `tests/test_stats.lua` cobre casos: log vazio, exclusão de raça, topN, períodos do dia, entries parciais (sem race/class/guild).

## [2.10.2] - 2026-12-07

### Fixed
- **Erro Lua em BG persistiu mesmo depois da v2.10.1.** O fix anterior cobriu `CHAT_MSG_GUILD` e `CHAT_MSG_ADDON`, mas pode haver outros caminhos (ou o próprio `issecretvalue` do Forever pode ter comportamento quirky). Duas mudanças defensivas:
  - **`IsSecret` agora usa `pcall(issecretvalue, v)`**: se a função não existir ou se a chamada em si lançar erro, retorna `true` (conservador — trata como secret). Antes podia propagar erro silenciosamente antes mesmo do caller checar.
  - **`MainHandler` inteiro envolto em `pcall`**: funciona como última linha de defesa contra qualquer erro Lua em qualquer handler de evento, incluindo bugs futuros. Erros são logados no chat local (throttled 30s) mostrando qual evento causou e a mensagem, em vez de propagar pro WoW e mostrar a caixinha genérica "AddOn error".

## [2.10.1] - 2026-12-07

### Fixed
- **Erro Lua "attempt to perform string conversion on a secret string value"** no handler `CHAT_MSG_GUILD` (introduzido na v2.9.1) e no `CHAT_MSG_ADDON`. Em battlegrounds, o servidor do Forever retorna os argumentos desses eventos (texto da mensagem, autor, sender, prefix) como **secret string values** — proteção de anti-tainting pra esconder informações identitárias dentro do BG. Chamar `string.match(secretValue, "...")` disparava:
  ```
  Message: attempt to perform string conversion on a secret string value (execution tainted by 'GnomeHunter')
  Stack: [C]: in function 'match'
         GnomeHunter.lua:3097
  ```
- **Fix**: envolve `arg1`..`arg4` com `Readable()` (helper que já existe e detecta `issecretvalue`) antes de qualquer operação de string. Em BG, agora retorna cedo silenciosamente em vez de crashar.

## [2.10.0] - 2026-12-07

### Added
- **`/gnomo stats`** com breakdowns analíticos do seu kill log local (os 5000 kills mais recentes gravados). Subcomandos:
  - `/gnomo stats class` — top 10 classes que você mais abateu (Warrior, Mage, Priest, etc.)
  - `/gnomo stats lvl` — distribuição por range de nível (1-19, 20-39, 40-49, 50-59, 60, ?)
  - `/gnomo stats time` — kills por período do dia em BRT (manhã, tarde, noite, madrugada)
  - `/gnomo stats race` — top 10 raças abatidas
  - `/gnomo stats` (sem argumentos) — dashboard completo com todos acima + total
- **Classe do alvo** é agora capturada via `UnitClass(unit)` no `ScanUnit`, cacheada por GUID (`guidClass`), passada pro `RegisterKill` e persistida em `GnomeHunterDB.killLog[i].class`. Kills de versões anteriores aparecem como "sem classe registrada" nos breakdowns.

### Scope
- Fase 1: rankings analíticos **locais** apenas (cada cliente vê os próprios kills). Fase 2 (sync agregado por classe/range entre clientes da guild) fica pra decisão futura quando houver tração.
- Zero mudança no protocolo de rede ou no sync. Clientes v2.9.x continuam participando normalmente.

## [2.9.3] - 2026-12-05

### Fixed (investigativo)
- **Tentativa concreta pra resolver o kill announce que não chega no /g pra alguns players.** O `/gnomo diag` da v2.9.2 confirmou (pelo Fluxomize) que as três variantes de `SendChatMessage` funcionam quando chamadas de slash command (hardware event). A diferença é que o `RegisterKill` chamado do handler `PARTY_KILL` dispara `SendChatMessage` + múltiplos `SendAddonMessage` no mesmo frame — a hipótese é competição por rate-limit do cliente.
- **Mudança**: `BroadcastMyScore` e `BroadcastMyEventScore` agora são deferidos via `C_Timer.After(0, ...)` depois do `SafeChat`. Isso deixa o `SendChatMessage` do announce sozinho no frame do `PARTY_KILL`, enquanto os addon messages rodam no frame seguinte (invisível pro usuário, sem perda funcional).
- O Capixaba na v2.6.0 anuncia direto do `PARTY_KILL` com sucesso, presumivelmente porque a v2.6.0 fazia muito menos broadcasts por kill. Essa mudança aproxima o v2.9.x do comportamento atômico da v2.6.0 sem perder as features de sync.

### Added
- **`/gnomo diag kill`**: subcomando novo que simula o fluxo exato do `RegisterKill` com valores fake. Dispara `SafeChat` + `BroadcastMyScore` deferido como se fosse um kill real, mas sem precisar matar alguém. Serve pra testar o fix em ambiente controlado — se `[DIAG] ... abateu o gnomo TesteDiag ...` aparece no `/g`, o fluxo funciona; se não, o problema é mais fundo que competição de frame.

## [2.9.2] - 2026-12-04

### Changed
- **Auto-abrir chat editbox quando o announce falha agora está DESLIGADO por default.** O comportamento da v2.9.1 (abrir automaticamente a caixa de chat pré-preenchida) atrapalhava no meio do PvP. Pra quem quiser o comportamento antigo: `/gnomo autoedit`.
- Migração: força off pra quem já estava com v2.9.1 (via `GnomeHunterDB.migratedAutoEditOff`).

### Added
- **`GnomeHunterDB.announceFailures`**: log silencioso (rolling buffer de 50) de todos os kill announces que não receberam echo em 3s. Cada entry registra timestamp, texto, e se `SendChatMessage` era hookeado por outro addon no momento.
- **`/gnomo diag`**: bateria de diagnóstico pra identificar por que o announce falha pra alguns players:
  1. Detecta se algum addon hookou `SendChatMessage` (comparando com referência original capturada no load).
  2. Lista addons carregados cujo nome contém "chat", "spam", "filter" ou "prat" — suspeitos de interceptar.
  3. Reporta se está em combate.
  4. Reporta `IsInGuild` e `opts.announce`.
  5. Mostra as últimas 5 falhas registradas.
  6. **Dispara 3 testes isolados no /g** com rótulos A/B/C: direto via referência original, via SafeChat, via pcall. Permite isolar qual caminho está sendo bloqueado.
- **Aviso compacto e throttled** (máximo 1 a cada 5min) no chat local quando o announce falha, só pra avisar que `/gnomo diag` existe. Sem popup, sem interrupção.

### Technical
- Nova constante `ORIGINAL_SendChatMessage = _G.SendChatMessage` capturada no addon load pra detecção de hook em outras versões.
- `LogAnnounceFailure` substitui `OfferEditBoxFallback` como ação padrão do timeout do echo detector.

## [2.9.1] - 2026-12-03

### Fixed
- **Kill announce no `/g` agora tem detecção automática de falha + fallback para hardware event.** Investigation com o Fluxomize mostrou que o `SendChatMessage` chega na guild pra alguns players e não para outros, sem padrão visível — sugerindo rate-limit do cliente ou competição com addon messages no mesmo frame. Mudanças:
  - **SafeChat é chamado ANTES dos broadcasts addon-channel** (`BroadcastMyScore`, `BroadcastMyEventScore`) em `RegisterKill`, maximizando a chance do chat passar antes de qualquer competição por rate-limit.
  - **Detector de echo via `CHAT_MSG_GUILD`**: depois do envio, o addon registra "estou esperando o echo desta mensagem". Se chegar em 3s, sucesso silencioso. Se não chegar, dispara fallback.
  - **Auto-fallback via `ChatFrame_OpenChat`**: quando o echo não vem, o chat editbox é aberto automaticamente pré-preenchido com `/g <mensagem>`. O usuário só aperta Enter — isso é 100% hardware event, funciona mesmo quando o send automático é dropado.
- **Novo toggle `/gnomo autoedit`** (default ON): desliga o auto-open do chat se preferir só o aviso no chat local pedindo pra rodar `/gnomo post edit` manualmente.

### Technical
- Novo `CHAT_MSG_GUILD` handler no `MainHandler` com `NoteGuildChatEcho` — só confirma echo quando `author == playerName`.
- `WaitForAnnounceEcho` dispara `C_Timer.After(3, ...)` cuja closure respeita o estado atômico `pendingEcho.fired`. Se outra mensagem for enviada antes do timer disparar, a antiga é abandonada silenciosamente.

## [2.9.0] - 2026-12-03

Code quality pass — varredura do addon procurando problemas latentes e
oportunidades de robustez. Nenhuma mudança de comportamento visível
para o usuário além dos itens adicionados na seção Added.

### Added
- **`/gnomo post edit`**: abre a caixa de chat com a última mensagem de anúncio pré-preenchida (`/g <mensagem>`), e o usuário aperta Enter pra enviar. Alternativa garantida quando o `SendChatMessage` automático é dropado silenciosamente pelo server.
- **`/gnomo status` com mais diagnóstico**: além do que já mostrava, agora inclui contagem de players no DB, eventos armazenados, tamanho do killLog, entradas no cache de sync (`lastDumpTo`), estado dos toggles (`announce`, `guildOnly`, `bountyAlerts`), contador de entradas puladas por chars inválidos no sync e os primeiros 80 caracteres do último anúncio.

### Fixed/hardened
- **Memory leak lento em `lastDumpTo`**: cache de `SendFullRanking` por peer agora é purgado a cada 10 min, removendo entradas mais antigas que `10 × SYNC_COOLDOWN`.
- **`SafeChat` trunca mensagens >240 bytes** com sufixo `...`. O limite do WoW é 255, mas nomes com acento em UTF-8 ocupam mais de 1 byte, então mantemos margem.
- **Guards defensivos em `Broadcast`, `Whisper`, `SafeChat`**: rejeitam payload/target vazios ou de tipo inválido antes de chamar a API.
- **Guard de `playerName` nulo em `RegisterKill`**: se o `PARTY_KILL` disparar antes do `PLAYER_LOGIN` resolver o nome, retorna silenciosamente em vez de crashar com `GnomeHunterDB.kills[nil] = ...`.
- **`EnsureEntry` trata nomes vazios** além de nil.
- **`BuildSyncMessages` conta e expõe entradas puladas**: nomes com `,`, `;` ou `:` quebram o protocolo e eram silenciosamente ignorados. Agora o contador `skippedSyncEntries` aparece em `/gnomo status` pra auditoria.
- **GC de eventos órfãos no login** (`GCOrphanEvents`): remove entries em `GnomeHunterDB.events` que não estão em `eventHistoryIds` nem referenciados como ativo/último. Herança de versões antigas ou de merges incompletos.

### Internal
- Nomes de constantes e organização mantidos. Nada mudou no protocolo de rede (`SCORE`, `SYNC`, `EVENT`, etc.), então clientes v2.8.x continuam interoperando.

## [2.8.5] - 2026-11-28

### Changed
- **Kill announce voltou a ser direto no `PARTY_KILL`** (comportamento da v2.6.0 que Fluxomize confirmou funcionar no server Forever). A teoria da v2.8.4 de que callbacks de evento eram bloqueados estava errada — o que v2.6.0 fazia com `SendChatMessage` direto do handler **funciona**, já que PARTY_KILL é processado no mesmo tick de uma ação sincronamente derivada do ataque do jogador.
- O **buffer `pendingAnnouncements`** e o `FlushPendingAnnouncements` da v2.8.4 foram removidos — causavam latência (precisava abrir a UI ou rodar outro slash pra postar) sem necessidade.

### Added
- **`GnomeHunterDB.lastKillAnnouncement`** guarda a última mensagem enviada. Caso o send direto caia silenciosamente por algum motivo, `/gnomo post` reenvia ela na hora (usando o slash como hardware event).

### Kept from 2.8.4
- `PublishRankingToGuild` continua enviando tudo síncrono (sem `C_Timer.After`), já que ali o teste com `/run C_Timer.After(0, ...)` confirmou o drop.

## [2.8.4] - 2026-11-28

### Fixed
- **Guild chat publishing now actually reaches `/g` on the WoW Forever server.** Investigation by Fluxomize revealed that Forever silently drops `SendChatMessage` calls made from asynchronous callbacks (`C_Timer.After`, event handlers like `PARTY_KILL`) as an anti-bot measure. Only chamadas em hardware events (digitação de slash, cliques de botão) são aceitas.
  - `/gnomo publish [N]` agora envia todas as linhas no **mesmo frame** do slash command (sem `C_Timer.After`). Como o próprio slash é hardware event, todas chegam no `/g`.
  - **Kill announcer**: `PARTY_KILL` não é hardware event, então mandar direto dali continuaria sendo descartado pelo server. A mensagem é agora enfileirada em um buffer (`pendingAnnouncements`, capacidade 50) e descarregada automaticamente na próxima ação do usuário — qualquer `/gnomo <algo>`, clique no minimap ou abrir a UI dispara o flush.
  - Novo comando: **`/gnomo post`** força o flush da fila imediatamente (útil se o usuário quer publicar agora sem fazer outra ação).
  - Print local avisa quando o primeiro anúncio entra na fila, pra deixar explícito que há algo a postar.

## [2.8.3] - 2026-11-28

### Added
- **Regression test suite** (`tests/`) running on Lua 5.1 standalone with full mocks of the WoW API. Covers the two recent production bugs so they can't come back silently:
  - `tests/test_time.lua` — `ParseBRTDateTime` / `FormatBRT` / `FormatDuration` round-trip across 4 different OS timezones (BRT, UTC, Tokyo, Honolulu), plus explicit anti-regression for the v2.8.0 "+6h shift" bug
  - `tests/test_safechat.lua` — `SafeChat` happy path, pipe escaping, graceful failure under `pcall`, local diagnostics, 10 s throttle, nil handling, long-message truncation
- **CI workflow** (`.github/workflows/tests.yml`) installs Lua 5.1 and runs both suites on every push and PR to `main` / `development`.

### Fixed
- **`SafeChat` throttle silently swallowed the very first error print** when it happened right after login/`/reload`. The initial value of `lastSafeChatErrorPrintAt` was `0` and `GetTime()` returns seconds since login, so right after loading `now - 0 < 10` kept the diagnostic from ever appearing. Initializer is now `-math.huge`, so the first failure is always reported. Found by the new regression tests.

## [2.8.2] - 2026-11-28

### Fixed
- **A failing `SendChatMessage` no longer breaks the addon.** The `SafeChat` helper, used by the kill announcer, the death announcer and the ranking publisher, now calls `SendChatMessage` under `pcall`. When the call fails (rate-limit, chat throttle, blocked character, taint in certain contexts), the addon:
  - prints the actual Lua error to the local chat (throttled to once every 10s to avoid flooding)
  - continues normally instead of surfacing the generic WoW "Interface action failed because of an AddOn" dialog
  - also prevents downstream features from being skipped (previously, a failure at `SafeChat` inside `RegisterKill` would silently cut the rest of the flow for that kill)
- Any user hitting the issue now sees the real underlying error in their chat and can report it directly, instead of having to guess.

## [2.8.1] - 2026-11-28

### Fixed
- **Event time entered in the UI was shifted by +6 hours on clients whose OS timezone is Brasília (UTC-3).** The helper `UtcTableToEpoch` subtracted the OS offset instead of adding it, so the BRT offset was applied twice (3h from the OS + 3h from the BRT conversion). Typing `17:00` created the event at `23:00 BRT`. Clients on a UTC OS were not affected, which is why the bug slipped through testing. The sign is now correct and the start/end time in the create-event modal matches what the user typed.

## [2.8.0] - 2026-11-28

### Added
- Full in-game UI for guild events: new `Evento` tab on the ranking window with its own filter, state badge next to the tabs, and a dynamic footer showing the time until the event starts or ends
- `+ Novo` button next to the tabs opens a dedicated modal (not a one-field popup) with four fields — Nome, Data `YYYY-MM-DD`, Hora `HH:MM`, Duração `em horas` — with tab navigation, Enter submits, sensible defaults (data/hora prefill to one hour from now, duration 2h) and an explicit "Horário de Brasília (BRT, UTC-3)" notice
- `Cancelar` button next to `+ Novo` opens a confirmation popup and cancels the active event, propagating the clear to the guild
- Tab tooltip shows event name, BRT window, and status (ativo / cancelado / encerrado / aguardando início)
- Minimap button tooltip now reports the active or last event with its countdown

### Changed
- Officer buttons for events (`+ Novo`, `Cancelar`) follow the same hide-for-non-officers policy introduced in v2.7.0 for bounty/reset buttons
- `Semanal` / `Geral` / `Evento` tabs resized (62 / 48 / 56 px) to fit the third tab without clipping the KILLS header
- `BuildRankingList`, `ScoreStore` and `MyRankAndScore` accept `view="event"` natively — resolves the store of the active event or the last finished one

### Internal
- Added `GetDisplayEvent()` helper used by the UI and the minimap tooltip
- Hide-zero policy of the weekly tab now also applies to the event tab (only you and players who scored in the event appear)

## [2.7.0] - 2026-11-28

### Added
- Full-ranking sync: on login and on `/gnomo sync` / Sync button, the client asks up to 2 guild members (officers first, then whoever knows the most players) for their complete ranking, so scores of players who are currently offline are received too
- Addon-message protocol: `SYNCOK:n` (candidate reply to `REQ`), `SYNCREQ:` (pick a peer), `SYNC:view:weekId:resetAt:name,pts,kc,ep;...` (chunked dump, ≤250 bytes per message, 0.3 s apart, 30 s cooldown per requester)
- Per-player reset epoch (`GnomeHunterDB.epoch`): `/gnomo resetme` stamps a new epoch so the MAX merge on other clients doesn't bring the old score back
- A client that missed an officer `RESETALL` while offline adopts it when an officer sends a dump with a newer `resetAt`

### Changed
- `SCORE` and `WSCORE` now merge with MAX instead of overwriting — a stale or wiped client no longer pulls everyone's copy of its score down
- `/gnomo resetall` (local wipe) is now recoverable: the next sync restores every score via MAX
- Officer check for your own actions (`IsGuildOfficer`) now uses your guild rank (0 or 1) — the same rule every other client uses to accept officer messages. Before, it used `CanGuildInvite()`, so a non-officer with invite rights could set bounties or reset the ranking only on their own client, while an officer without invite rights couldn't use the buttons
- Officer buttons (`Player`, `Guild`, `Clear`, `Reset`) are hidden for non-officers instead of disabled; `Help` moves into the `Reset` slot. `Clear` was previously never disabled
- `/gnomo test` only previews the points a kill would give; it no longer records, syncs or announces a kill (anyone could farm points with it)

### Compatibility
- v2.6.x clients still answer `REQ` and receive `SCORE`/`WSCORE` as before; they're just never picked as full-sync peers
- A `/gnomo resetme` done on a v2.6.x client is not seen by v2.7 clients (they keep the higher value)

## [2.6.0] - 2026-11-27

### Added
- Officer-configurable guild events with a start datetime + duration (Brasília time, UTC-3), producing a dedicated ranking exclusive to the event window while the kills still count for weekly and all-time rankings
- Only one event active at a time; creating a new event cancels the previous one
- Event history keeps the 5 most recent events (FIFO)
- Guild chat announcements for event start (with end time in BRT) and end (naming the champion)
- Individual local kill log (`GnomeHunterDB.killLog`, rolling buffer of 5000 entries) tagged with `eventId`, `race`, `victim`, `lvl`, server time
- Slash commands: `/gnomo event create "Nome" YYYY-MM-DD HH:MM <horas>`, `/gnomo event cancel`, `/gnomo event info`, `/gnomo event help`
- Addon-message protocol for event sync: `EVENT`, `EVENTCLR`, `EVENTREQ`, `ESCORE` — all officer-only on destructive payloads (`IsRosterOfficer(sender)`)
- `TickEvents()` piggybacks on the existing 30s ticker to detect start/end transitions and fire the guild announcements

### Preserved
- Officer-only reset rule (`GNOMEHUNTER_RESETALL`) untouched; `RESETALL` does not clear event stores (events are independent of the ranking lifecycle)
- Full backward compatibility with v2.5.x clients — they ignore unknown event payloads and keep seeing weekly and all-time rankings as before

### Known gap
- In-game UI for event creation (popup with EditBoxes + button) is not in this release; event creation remains slash-only. The ranking "Evento" tab, countdown and announcements all work. UI follow-up tracked in PR #3 (draft).

## [2.5.0] - 2026-11-21

### Added
- Weekly ranking tab that resets every Tuesday at 12:00 Brasília time (UTC-3), synchronized across the guild using the server clock
- All-time ranking tab alongside the weekly view
- Guild-wide score broadcasting over an invisible guild addon channel (no spam on `/g`)
- Separate tracking of raw kills and bonus points (points breakdown stays visible without inflating the kill count)
- Color-coded top 3 (gold / silver / bronze) and own-row highlight
- Guild-only filter to hide players who have left the guild

### Changed
- Deduplication of short-name and full-name entries via guild roster (keeps the max, never sums duplicates)

## [2.4.17]

Earlier versions — see git history.
