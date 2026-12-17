-- GnomeHunter v2.11.0 - nova aba Stats na UI com breakdowns visuais
--                       do killLog local: total kills, players únicos, pontos,
--                       top 3 raças (sem Gnome), top 3 classes e top 3 guilds
--                       inimigas. Toggle Meu|Guild (Guild desabilitado até
--                       Fase 2 ter sync agregado). Guild do alvo agora é
--                       persistida no killLog pra alimentar o breakdown.
-- Estratégia de kill baseada no Spy (WoW Forever / Interface 16001)

local BOOT = CreateFrame("Frame")
BOOT:RegisterEvent("ADDON_LOADED")
BOOT:SetScript("OnEvent", function(self, event, loadedName)
    if event ~= "ADDON_LOADED" or loadedName ~= "GnomeHunter" then return end
    self:UnregisterEvent("ADDON_LOADED")

    -- =================================================================
    -- Constantes
    -- =================================================================
    local ADDON_PREFIX   = "GNMHUNT"
    local VERSION        = "2.11.0"

    -- Captura a referência original de SendChatMessage no load, ANTES de qualquer
    -- outro addon potencialmente hookar o global. Usada por /gnomo diag pra
    -- comparar com a versão atual e detectar se algum addon substituiu.
    local ORIGINAL_SendChatMessage = _G.SendChatMessage

    local BOUNTY_BONUS   = 10    -- pontos extras pelo bounty de player
    local GUILD_BONUS    = 1     -- pontos extras por matar qualquer um da guild bounty
    local ALERT_COOLDOWN = 60    -- segundos entre alertas do mesmo nome
    local MAX_PUBLISH    = 20    -- máximo de linhas de ranking no /gnomo publish

    -- Eventos
    local EVENT_NAME_MAX_LEN   = 40    -- limite de caracteres do nome
    local EVENT_MAX_DURATION_H = 168   -- máximo de 7 dias (168h) por evento
    local EVENT_HISTORY_MAX    = 5     -- quantos eventos encerrados manter em histórico
    local KILLLOG_MAX          = 5000  -- rolling buffer local de kills

    -- Sync do ranking inteiro
    local SYNC_PEERS      = 2     -- de quantos membros pedir o ranking completo
    local SYNC_PICK_DELAY = 5     -- segundos coletando SYNCOK antes de escolher os peers
    local SYNC_SEND_GAP   = 0.3   -- intervalo entre mensagens do dump (evita throttle)
    local SYNC_MSG_MAX    = 250   -- addon message tem limite de 255 bytes
    local SYNC_COOLDOWN   = 30    -- segundos mínimos entre dumps pro mesmo player

    -- Brasília = UTC-3, sem horário de verão desde 2019
    local BRT_OFFSET = -3 * 3600

    -- Ranking semanal: vira toda terça às 12:00 de Brasília (UTC-3, sem horário de
    -- verão) = terça 15:00 UTC. Âncora: terça 2024-01-02 15:00:00 UTC.
    -- Usamos o relógio do SERVIDOR (GetServerTime) pra todos os clientes
    -- da guild concordarem sobre qual é a semana atual.
    local WEEK_SECONDS   = 7 * 24 * 60 * 60
    local WEEK_ANCHOR    = 1704207600

    -- =================================================================
    -- DB
    -- =================================================================
    GnomeHunterDB = GnomeHunterDB or {}
    GnomeHunterDB.kills  = GnomeHunterDB.kills  or {}   -- pontos (com bônus de bounty)
    GnomeHunterDB.kcount = GnomeHunterDB.kcount or {}   -- kills brutos (1 por kill, sem bônus)
    GnomeHunterDB.opts   = GnomeHunterDB.opts   or {}
    -- Migração: se kcount vazio e kills populado, aproxima kcount como se tudo valesse 1pt
    for name, pts in pairs(GnomeHunterDB.kills) do
        if GnomeHunterDB.kcount[name] == nil then
            GnomeHunterDB.kcount[name] = pts
        end
    end
    if GnomeHunterDB.opts.guildOnly     == nil then GnomeHunterDB.opts.guildOnly     = false end
    if GnomeHunterDB.opts.bountyAlerts  == nil then GnomeHunterDB.opts.bountyAlerts  = true  end
    if GnomeHunterDB.opts.announce      == nil then GnomeHunterDB.opts.announce      = true  end
    if GnomeHunterDB.opts.announceDeath == nil then GnomeHunterDB.opts.announceDeath = false end
    -- Se true, quando o kill announce não aparecer de volta em 3s (detectado via
    -- CHAT_MSG_GUILD echo), auto-abre o chat editbox pré-preenchido pra você só
    -- apertar Enter. Default DESLIGADO desde v2.9.2 — abrir o editbox no meio
    -- do PvP atrapalha demais. Pra ligar: /gnomo autoedit.
    if GnomeHunterDB.opts.announceAutoEdit == nil then GnomeHunterDB.opts.announceAutoEdit = false end
    -- Migração: força off pra quem já estava com v2.9.1 autoedit=true por default
    if not GnomeHunterDB.migratedAutoEditOff then
        GnomeHunterDB.opts.announceAutoEdit = false
        GnomeHunterDB.migratedAutoEditOff = true
    end

    -- Log silencioso de falhas de kill announce (echo não chegou em 3s).
    -- Usado pelo /gnomo diag pra diagnóstico. Rolling buffer de 50 entradas.
    GnomeHunterDB.announceFailures = GnomeHunterDB.announceFailures or {}
    do
        local v = GnomeHunterDB.opts.rankView
        if v ~= "all" and v ~= "event" and v ~= "stats" then
            GnomeHunterDB.opts.rankView = "week"
        end
    end
    GnomeHunterDB.opts.statsScope = GnomeHunterDB.opts.statsScope or "mine"

    -- Ranking semanal: mesma estrutura do geral (kills = pts, kcount = kills brutos),
    -- mais o weekId da semana a que esses números pertencem.
    GnomeHunterDB.weekly        = GnomeHunterDB.weekly        or {}
    GnomeHunterDB.weekly.weekId = GnomeHunterDB.weekly.weekId or -1
    GnomeHunterDB.weekly.kills  = GnomeHunterDB.weekly.kills  or {}
    GnomeHunterDB.weekly.kcount = GnomeHunterDB.weekly.kcount or {}
    -- Migração: força off pra quem já estava com announceDeath ligado por padrão em v2.4.15
    if not GnomeHunterDB.migratedDeathOff then
        GnomeHunterDB.opts.announceDeath = false
        GnomeHunterDB.migratedDeathOff = true
    end

    -- player bounty: { name, race, setBy, setAt }
    GnomeHunterDB.bounty          = GnomeHunterDB.bounty          or nil
    GnomeHunterDB.bountyClearedAt = GnomeHunterDB.bountyClearedAt or 0

    -- guild bounty: { name (= nome da guild), setBy, setAt }
    GnomeHunterDB.guildBounty          = GnomeHunterDB.guildBounty          or nil
    GnomeHunterDB.guildBountyClearedAt = GnomeHunterDB.guildBountyClearedAt or 0

    GnomeHunterDB.minimap = GnomeHunterDB.minimap or { angle = 0.45, hide = false }
    GnomeHunterDB.resetAt = GnomeHunterDB.resetAt or 0
    -- Época do score de cada player: [nome] = serverTime do último /gnomo resetme.
    -- Usado no sync por MAX pra não ressuscitar score que o dono zerou.
    GnomeHunterDB.epoch = GnomeHunterDB.epoch or {}

    -- Eventos
    -- GnomeHunterDB.events[eventId] = {
    --   id, name, startAt, endAt, setBy, setAt,  (metadata)
    --   kills  = { [player] = pts  },            (agregado sincronizado)
    --   kcount = { [player] = kcnt },
    --   finished = bool, cancelled = bool,
    -- }
    GnomeHunterDB.events          = GnomeHunterDB.events          or {}
    GnomeHunterDB.activeEventId   = GnomeHunterDB.activeEventId   or nil
    GnomeHunterDB.lastEventId     = GnomeHunterDB.lastEventId     or nil  -- último encerrado (p/ exibição quando sem ativo)
    GnomeHunterDB.eventHistoryIds = GnomeHunterDB.eventHistoryIds or {}   -- array FIFO dos últimos EVENT_HISTORY_MAX
    GnomeHunterDB.eventCancelsAt  = GnomeHunterDB.eventCancelsAt  or {}   -- [eventId] = clearedAt (anti-loop)

    -- Kill log local do PRÓPRIO player (rolling buffer).
    -- Entries: { at = <serverUnix>, pts = N, race = "Gnome"|..., victim = "...", lvl = N, eventId = "..." or nil }
    GnomeHunterDB.killLog = GnomeHunterDB.killLog or {}

    -- =================================================================
    -- Estado
    -- =================================================================
    local playerName, playerGUID
    local playerKey  -- nome normalizado do próprio player (lowercase, sem realm)
    local guidRace   = {}   -- GUID -> englishRace
    local guidName   = {}   -- GUID -> nome
    local guidGuild  = {}   -- GUID -> nome da guild
    local guidLevel  = {}   -- GUID -> nível do player
    local guidClass  = {}   -- GUID -> classe inglesa (WARRIOR, MAGE, PRIEST, ...)
    local guildSet   = {}   -- normKey -> nome original (roster atual)
    local lastAlertAt = {}  -- [key] = GetTime() último alerta

    -- Pega o nome completo da unit incluindo sobrenome (Forever usa "First Last").
    -- Tenta GetUnitName primeiro (retorna o nome com sobrenome no retail),
    -- cai pra UnitName como fallback.
    local function GetFullName(unit)
        unit = unit or "player"
        if GetUnitName then
            local ok, n = pcall(GetUnitName, unit, false)
            if ok and type(n) == "string" and n ~= "" then return n end
        end
        if UnitName then
            local n = UnitName(unit)
            if type(n) == "string" and n ~= "" then return n end
        end
        return nil
    end

    -- Normaliza nome para comparação. No Forever o nome tem sobrenome com hífen
    -- ("First-Last"), então NÃO cortamos no primeiro '-'. Só removemos o sufixo
    -- "-RealmName" se estivermos em multi-realm (ou se a API retornar com realm).
    local function NormKey(name)
        if type(name) ~= "string" or name == "" then return nil end
        local myRealm = GetRealmName and GetRealmName() or ""
        if myRealm ~= "" then
            local escaped = myRealm:gsub("([%%%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
            name = name:gsub("%-" .. escaped .. "$", "")
        end
        name = name:gsub("^%s+", ""):gsub("%s+$", "")
        return string.lower(name)
    end

    -- Retorna só o primeiro nome (antes do primeiro espaço OU hífen), em lowercase.
    -- Forever usa espaço ("Bollha Tall"); alguns realms usam hífen ("Bollha-Tall").
    local function FirstName(name)
        if type(name) ~= "string" then return nil end
        local first = string.match(name, "^([^%- ]+)")
        return first and string.lower(first) or nil
    end

    -- Match tolerante para bounty: exato, ou se o bounty foi digitado só com o primeiro
    -- nome, bate contra o primeiro nome do alvo. Ex: setar "Bollha" bate em "Bollha Tall".
    local function NameMatchesBounty(victim, bountyName)
        if not victim or not bountyName then return false end
        local vk = NormKey(victim)
        local bk = NormKey(bountyName)
        if not vk or not bk then return false end
        if vk == bk then return true end
        -- Match parcial: bounty é SÓ o primeiro nome (sem sobrenome)
        local vFirst = FirstName(victim)
        local bFirst = FirstName(bountyName)
        if vFirst and bFirst and vFirst == bFirst and bk == bFirst then
            return true
        end
        return false
    end

    -- referências de UI
    local rankFrame
    local bountyPlayerText, bountyGuildText
    local scoreText, rankText, scoreLabel
    local tabWeek, tabAll, tabEvent, tabStats, eventStateBadge, footerHint, rhRight
    local rankLines = {}
    local guildCheck, alertCheck, announceCheck
    local btnSetBounty, btnSetGuildBounty, btnClearBounty, btnReset
    local btnPublish, btnHelp, btnCreateEvent, btnCancelEvent
    -- Widgets da aba Stats (criados em BuildGUI)
    local statsPanel
    local statsCardKills, statsCardPlayers, statsCardPts
    local statsSecRaces, statsSecClasses, statsSecGuilds
    local tabScopeMine, tabScopeGuild

    -- Forward declaration (ScheduleRosterRefresh e outras helpers chamam antes da definição)
    local RefreshRankFrame
    local TickEvents, AnnounceEventStart, AnnounceEventEnd
    local ShowCreateEventFrame  -- declarado depois dos StaticPopupDialogs

    -- =================================================================
    -- Helpers de valor secreto (Forever)
    -- =================================================================
    -- issecretvalue() não é nativa de Lua — é uma função global injetada pelo
    -- cliente do Forever. Em alguns contextos (ou se a função não existe em
    -- certas versões), chamá-la direto com um secret value pode lançar erro
    -- antes mesmo do caller conseguir checar o retorno. Envolvemos em pcall
    -- pra garantir que IsSecret() nunca lança — pior caso: devolve true (trata
    -- como secret por precaução, retornando nil em Readable).
    local function IsSecret(v)
        if type(issecretvalue) ~= "function" then return false end
        local ok, res = pcall(issecretvalue, v)
        if not ok then return true end  -- conservador: se pcall falhou, assume secret
        return res == true
    end
    local function Readable(v)
        if v == nil or IsSecret(v) then return nil end
        return v
    end

    local function Print(msg)
        DEFAULT_CHAT_FRAME:AddMessage("|cFFFF8000[GnomeHunter]|r " .. tostring(msg))
    end

    -- =================================================================
    -- Semana (ranking semanal)
    -- =================================================================
    local function ServerNow()
        if GetServerTime then
            local ok, t = pcall(GetServerTime)
            if ok and type(t) == "number" and t > 0 then return t end
        end
        return time()
    end

    local function CurrentWeekId()
        return math.floor((ServerNow() - WEEK_ANCHOR) / WEEK_SECONDS)
    end

    -- Segundos até a próxima virada (terça 12:00 BRT)
    local function SecondsToWeeklyReset()
        local nextReset = WEEK_ANCHOR + (CurrentWeekId() + 1) * WEEK_SECONDS
        return math.max(0, nextReset - ServerNow())
    end

    local function FormatDuration(sec)
        sec = math.floor(sec)
        local d = math.floor(sec / 86400)
        local h = math.floor((sec % 86400) / 3600)
        local m = math.floor((sec % 3600) / 60)
        if d > 0 then return ("%dd %dh"):format(d, h) end
        if h > 0 then return ("%dh %dmin"):format(h, m) end
        return ("%dmin"):format(m)
    end

    -- Zera o ranking semanal se a semana virou. Retorna true se zerou.
    local function EnsureWeek()
        local w = GnomeHunterDB.weekly
        local cur = CurrentWeekId()
        if w.weekId == cur then return false end
        w.weekId = cur
        wipe(w.kills)
        wipe(w.kcount)
        return true
    end

    -- Retorna o evento que deve aparecer na aba "Evento":
    -- preferência: ativo > último encerrado > nil
    local function GetDisplayEvent()
        if GnomeHunterDB.activeEventId then
            return GnomeHunterDB.events[GnomeHunterDB.activeEventId]
        end
        if GnomeHunterDB.lastEventId then
            return GnomeHunterDB.events[GnomeHunterDB.lastEventId]
        end
        return nil
    end

    -- Store de score por view: "week" (semanal), "event" (evento em exibição) ou "all".
    -- "event" devolve o store do evento ativo/último; se não houver nenhum,
    -- um store vazio isolado pra UI renderizar "sem dados".
    local EMPTY_STORE = { kills = {}, kcount = {} }
    local function ScoreStore(view)
        if view == "week"  then return GnomeHunterDB.weekly end
        if view == "event" then
            local e = GetDisplayEvent()
            if e then return e end
            return EMPTY_STORE
        end
        return GnomeHunterDB
    end
    -- stores que RegisterKill incrementa automaticamente (evento é separado:
    -- depende de ser o ativo no momento do kill)
    local SCORE_STORES = { "all", "week" }

    local function ViewLabel(view)
        if view == "week"  then return "Semanal" end
        if view == "event" then return "Evento"  end
        return "Geral"
    end

    -- =================================================================
    -- Eventos (ranking configurável por oficial)
    --
    -- HORA DO SERVIDOR: GetServerTime() retorna unix epoch (UTC).
    -- Internamente usamos UTC. Toda interação com o usuário usa BRT
    -- (UTC-3, sem horário de verão). Mensagens, popups e anúncios
    -- sempre formatam "DD/MM HH:MM BRT".
    -- =================================================================

    -- time(table) do Lua interpreta a tabela como LOCAL (do SO) e devolve epoch UTC.
    -- Essa helper interpreta a tabela como UTC devolvendo epoch UTC, independente do SO.
    --
    -- SE MUDAR ESSA FUNÇÃO (ou ParseBRTDateTime / FormatBRT / FormatDuration),
    -- ATUALIZE TAMBÉM tests/lib/time_impl.lua. O CI em
    -- .github/workflows/tests.yml roda os testes de regressão em cada push/PR.
    --
    -- Dedução:
    --   time()                     = epoch UTC atual
    --   time(date("!*t"))          = tabela UTC atual, interpretada como LOCAL
    --                                → retorna epoch UTC "deslocado" pelo offset do SO
    --   offsetSO = time() - time(date("!*t")) = quantos segundos a LOCAL está DEPOIS da UTC.
    --     - SO em UTC  → offsetSO =  0
    --     - SO em BRT  → offsetSO = -10800 (BRT está 3h atrás de UTC)
    --   time(t) com t = {hour=17}:
    --     - SO em UTC: devolve o epoch de 17:00 UTC (já é o que queremos)
    --     - SO em BRT: devolve o epoch de 17:00 BRT = 20:00 UTC (3h a mais que o desejado)
    --   A correção pra obter "a tabela t interpretada como UTC" é SOMAR offsetSO
    --   (que é negativo em BRT, portanto subtrai as 3h extras).
    local function UtcTableToEpoch(t)
        local offsetSO = time() - time(date("!*t"))
        return time(t) + offsetSO
    end

    -- Converte "YYYY-MM-DD HH:MM" (BRT) para unix epoch UTC. nil se inválido.
    local function ParseBRTDateTime(str)
        if type(str) ~= "string" then return nil end
        local Y, M, D, h, m = string.match(str, "^(%d%d%d%d)%-(%d%d)%-(%d%d)%s+(%d%d):(%d%d)$")
        if not Y then return nil end
        Y, M, D, h, m = tonumber(Y), tonumber(M), tonumber(D), tonumber(h), tonumber(m)
        if not (Y and M and D and h and m) then return nil end
        if M < 1 or M > 12 or D < 1 or D > 31 or h < 0 or h > 23 or m < 0 or m > 59 then
            return nil
        end
        -- Interpreta a tabela como UTC, depois subtrai o BRT_OFFSET (-3h) para
        -- obter o epoch UTC real: 20:00 BRT = 23:00 UTC → epoch + 3h.
        local epochIfUtc = UtcTableToEpoch({ year = Y, month = M, day = D, hour = h, min = m, sec = 0 })
        return epochIfUtc - BRT_OFFSET
    end

    -- Formata unix UTC como "DD/MM HH:MM BRT"
    local function FormatBRT(utc)
        local brt = utc + BRT_OFFSET   -- converte UTC pra "epoch como se fosse BRT"
        -- date("!") trata como UTC, então passar brt devolve os componentes BRT
        local t = date("!*t", brt)
        return ("%02d/%02d %02d:%02d BRT"):format(t.day, t.month, t.hour, t.min)
    end

    -- Garante que o evento ativo ainda está dentro da janela; se expirou, encerra.
    -- Retorna "started" (anúncio start pendente), "ended" (anúncio end pendente), ou nil.
    -- O anúncio real é feito pelo caller (que tem acesso a SafeChat).
    local function PollActiveEvent()
        local now = ServerNow()
        -- Começa um evento futuro que já chegou a hora?
        if not GnomeHunterDB.activeEventId then
            for id, e in pairs(GnomeHunterDB.events) do
                if (not e.finished) and (not e.cancelled)
                   and e.startAt <= now and now < e.endAt then
                    GnomeHunterDB.activeEventId = id
                    if not e.announcedStart then
                        e.announcedStart = true
                        return "started", e
                    end
                    return nil
                end
            end
        else
            local e = GnomeHunterDB.events[GnomeHunterDB.activeEventId]
            if not e or e.cancelled then
                GnomeHunterDB.activeEventId = nil
                return nil
            end
            if now >= e.endAt then
                e.finished = true
                GnomeHunterDB.lastEventId = GnomeHunterDB.activeEventId
                GnomeHunterDB.activeEventId = nil
                if not e.announcedEnd then
                    e.announcedEnd = true
                    return "ended", e
                end
            end
        end
        return nil
    end

    -- true se o evento ID está ativo AGORA (dentro da janela)
    local function IsEventActiveNow(eventId)
        local e = eventId and GnomeHunterDB.events[eventId]
        if not e or e.cancelled or e.finished then return false end
        local now = ServerNow()
        return e.startAt <= now and now < e.endAt
    end

    -- Gera um ID único para novo evento
    local function NewEventId()
        return ("evt_%d_%d"):format(ServerNow(), math.random(0, 9999))
    end

    -- Mantém o histórico limitado aos EVENT_HISTORY_MAX mais recentes
    local function PruneEventHistory()
        local ids = GnomeHunterDB.eventHistoryIds
        while #ids > EVENT_HISTORY_MAX do
            local oldest = table.remove(ids, 1)
            if oldest and oldest ~= GnomeHunterDB.activeEventId and oldest ~= GnomeHunterDB.lastEventId then
                GnomeHunterDB.events[oldest] = nil
            end
        end
    end

    -- Limpa eventos órfãos (no DB mas sem referência no histórico nem como
    -- ativo/último). Roda uma vez no login pra limpar lixo de versões antigas.
    local function GCOrphanEvents()
        local ids = GnomeHunterDB.eventHistoryIds or {}
        local known = {}
        for _, id in ipairs(ids) do known[id] = true end
        if GnomeHunterDB.activeEventId then known[GnomeHunterDB.activeEventId] = true end
        if GnomeHunterDB.lastEventId   then known[GnomeHunterDB.lastEventId]   = true end
        local removed = 0
        for id in pairs(GnomeHunterDB.events) do
            if not known[id] then
                GnomeHunterDB.events[id] = nil
                removed = removed + 1
            end
        end
        return removed
    end

    -- Append-only ao kill log local, com prune do tamanho
    local function AppendKillLog(entry)
        local log = GnomeHunterDB.killLog
        log[#log + 1] = entry
        if #log > KILLLOG_MAX then
            -- remove a entrada mais antiga preservando ordem (tira do início)
            table.remove(log, 1)
        end
    end

    local function EnsureEntry(name)
        if type(name) ~= "string" or name == "" then return end
        for _, view in ipairs(SCORE_STORES) do
            local s = ScoreStore(view)
            if not s.kills[name]  then s.kills[name]  = 0 end
            if not s.kcount[name] then s.kcount[name] = 0 end
        end
    end

    -- Broadcast para a guild inteira
    local function Broadcast(payload)
        if type(payload) ~= "string" or payload == "" then return end
        if not IsInGuild() then return end
        if C_ChatInfo and C_ChatInfo.SendAddonMessage then
            pcall(C_ChatInfo.SendAddonMessage, ADDON_PREFIX, payload, "GUILD")
        elseif SendAddonMessage then
            pcall(SendAddonMessage, ADDON_PREFIX, payload, "GUILD")
        end
    end

    -- Escapa | (caractere de escape de cores do WoW) para || - exigido por SendChatMessage.
    -- Trunca pra ficar sob 240 bytes (limite do WoW é 255; margem defensiva).
    -- Com pcall: um SendChatMessage que falha (rate-limit, chat throttle, char
    -- bloqueado, tainting em certos contextos) não quebra mais o RegisterKill /
    -- PublishRankingToGuild / qualquer caminho que publica na guild. O erro real é
    -- registrado no chat local, pra diagnóstico.
    --
    -- SE MUDAR ESSA FUNÇÃO, ATUALIZE TAMBÉM tests/lib/safechat_impl.lua.
    -- O CI em .github/workflows/tests.yml roda os testes de regressão em cada push/PR.
    -- -math.huge garante que a primeira falha sempre imprime, mesmo logo após
    -- o login (quando GetTime() ainda é 0 ou perto disso).
    local CHAT_MSG_MAX = 240  -- margem segura abaixo do limite de 255 do WoW
    local lastSafeChatErrorPrintAt = -math.huge
    local function SafeChat(msg, channel)
        if type(msg) ~= "string" or msg == "" then return end
        if type(channel) ~= "string" or channel == "" then return end
        msg = msg:gsub("|", "||")
        -- Trunca mensagens que ficariam acima do limite do WoW. Prefixo "..." avisa
        -- o leitor que a mensagem foi cortada. #msg é byte-count (nomes com acento
        -- ocupam mais de 1 byte em UTF-8).
        if #msg > CHAT_MSG_MAX then
            msg = msg:sub(1, CHAT_MSG_MAX - 3) .. "..."
        end
        local ok, err = pcall(SendChatMessage, msg, channel)
        if not ok then
            -- Throttle: imprime o erro no máximo 1x a cada 10s pra não floodar o chat local
            local now = GetTime and GetTime() or 0
            if now - lastSafeChatErrorPrintAt >= 10 then
                lastSafeChatErrorPrintAt = now
                Print(("|cFFFF4040SafeChat falhou:|r %s"):format(tostring(err)))
                Print(("|cFF888888  msg: %s|r"):format(string.sub(msg, 1, 120)))
                Print(("|cFF888888  canal: %s|r"):format(tostring(channel)))
            end
        end
    end

    -- Envia addon msg direto para um player (WHISPER) - usado para responder requests
    local function Whisper(payload, target)
        if type(payload) ~= "string" or payload == "" then return end
        if type(target) ~= "string" or target == "" then return end
        if C_ChatInfo and C_ChatInfo.SendAddonMessage then
            pcall(C_ChatInfo.SendAddonMessage, ADDON_PREFIX, payload, "WHISPER", target)
        elseif SendAddonMessage then
            pcall(SendAddonMessage, ADDON_PREFIX, payload, "WHISPER", target)
        end
    end

    -- Se target for passado, whisper direto. Senão, broadcast pra guild.
    local function SendMyScore(target)
        if not playerName then return end
        local payload = ("SCORE:%s:%d:%d"):format(
            playerName,
            GnomeHunterDB.kills[playerName]  or 0,
            GnomeHunterDB.kcount[playerName] or 0)
        -- Score semanal vai numa mensagem separada: clientes antigos ignoram
        -- comandos desconhecidos, então isso não quebra quem ainda está na v2.4.
        EnsureWeek()
        local w = GnomeHunterDB.weekly
        local wpayload = ("WSCORE:%s:%d:%d:%d"):format(
            playerName, w.weekId,
            w.kills[playerName]  or 0,
            w.kcount[playerName] or 0)
        if target then
            Whisper(payload, target); Whisper(wpayload, target)
        else
            Broadcast(payload); Broadcast(wpayload)
        end
    end
    local function BroadcastMyScore() SendMyScore(nil) end

    -- Se target for passado, envia só pra ele (WHISPER); senão, broadcast GUILD
    local function SendBounty(target)
        local b = GnomeHunterDB.bounty
        if not (b and b.name) then return end
        local payload = ("BOUNTY:%s:%s:%s:%d"):format(b.name, b.race or "Gnome", b.setBy or "?", b.setAt or 0)
        if target then Whisper(payload, target) else Broadcast(payload) end
    end
    local function BroadcastBounty() SendBounty(nil) end
    local function BroadcastBountyClear()
        Broadcast("BOUNTYCLR:" .. (GnomeHunterDB.bountyClearedAt or time()))
    end

    local function SendGuildBounty(target)
        local b = GnomeHunterDB.guildBounty
        if not (b and b.name) then return end
        local payload = ("GBNTY:%s:%s:%d"):format(b.name, b.setBy or "?", b.setAt or 0)
        if target then Whisper(payload, target) else Broadcast(payload) end
    end
    local function BroadcastGuildBounty() SendGuildBounty(nil) end
    local function BroadcastGuildBountyClear()
        Broadcast("GBCLR:" .. (GnomeHunterDB.guildBountyClearedAt or time()))
    end

    -- Envia metadata de um evento (oficial). Formato:
    -- EVENT:id:startAt:endAt:setBy:setAt:name
    -- Nome é o ÚLTIMO campo porque é o único com conteúdo livre (pode ter ':' ou não).
    local function SendEvent(target, eventId)
        local e = eventId and GnomeHunterDB.events[eventId]
        if not e then return end
        -- Nome sanitizado: troca ':' por ' ' pra não colidir com separador do protocolo
        local safeName = string.gsub(e.name or "", ":", " ")
        local payload = ("EVENT:%s:%d:%d:%s:%d:%s"):format(
            e.id, e.startAt, e.endAt, e.setBy or "?", e.setAt or 0, safeName)
        if target then Whisper(payload, target) else Broadcast(payload) end
    end
    local function BroadcastEvent(eventId) SendEvent(nil, eventId) end
    local function BroadcastEventClear(eventId)
        local at = GnomeHunterDB.eventCancelsAt[eventId] or time()
        Broadcast(("EVENTCLR:%s:%d"):format(eventId, at))
    end

    -- Envia meu score em um evento específico (agregado)
    local function SendEventScore(target, eventId)
        if not playerName then return end
        local e = eventId and GnomeHunterDB.events[eventId]
        if not e then return end
        local pts = (e.kills and e.kills[playerName]) or 0
        local kc  = (e.kcount and e.kcount[playerName]) or 0
        local payload = ("ESCORE:%s:%s:%d:%d"):format(eventId, playerName, pts, kc)
        if target then Whisper(payload, target) else Broadcast(payload) end
    end
    local function BroadcastMyEventScore(eventId) SendEventScore(nil, eventId) end

    -- =================================================================
    -- Guild roster  (GuildRoster() é ASSÍNCRONO: pede ao server, resposta
    -- chega depois via GUILD_ROSTER_UPDATE. Separamos request e iteração.)
    -- =================================================================
    local guildRanks = {}  -- normKey -> rankIndex (0 = GM, 1 = primeiro oficial, etc.)

    -- Pede o roster ao server (async). Não lê nada.
    local function RequestGuildRoster()
        if not IsInGuild() then return end
        if C_GuildInfo and C_GuildInfo.GuildRoster then
            pcall(C_GuildInfo.GuildRoster)
        elseif GuildRoster then
            pcall(GuildRoster)
        end
    end

    -- Lê o roster já populado pelo client. Não dispara request.
    local function RefreshGuildRoster()
        if not IsInGuild() then return end
        wipe(guildSet)
        wipe(guildRanks)
        local n = GetNumGuildMembers and GetNumGuildMembers() or 0
        for i = 1, n do
            local fullName, _, rankIndex = GetGuildRosterInfo(i)
            if type(fullName) == "string" then
                local key = NormKey(fullName)
                if key then
                    guildSet[key] = fullName
                    guildRanks[key] = rankIndex
                end
            end
        end
        -- Agora que temos nomes completos, migra entries curtas do DB
        if n > 0 and MigrateKillsToFullNames then
            MigrateKillsToFullNames()
        end
    end

    -- Pede + agenda releituras em 1s e 4s para pegar a resposta assíncrona
    local function ScheduleRosterRefresh()
        RequestGuildRoster()
        RefreshGuildRoster()   -- tenta imediato caso o client já tenha cache
        if C_Timer and C_Timer.After then
            C_Timer.After(1, function() RefreshGuildRoster(); RefreshRankFrame() end)
            C_Timer.After(4, function() RefreshGuildRoster(); RefreshRankFrame() end)
        end
    end

    -- Checa se um nome arbitrário é oficial, consultando o roster
    -- (defensivo: aceita rankIndex 0 ou 1 - GM + primeiro oficial)
    local function IsRosterOfficer(name)
        local key = NormKey(name)
        if not key then return false end
        local rank = guildRanks[key]
        return rank ~= nil and rank <= 1
    end

    -- Eu sou oficial? Mesmo critério que os outros clientes usam pra validar
    -- minhas mensagens (IsRosterOfficer), senão eu faria ações que ninguém aceita.
    local function IsGuildOfficer()
        if not IsInGuild() then return false end
        if GetGuildInfo then
            local _, _, rankIndex = GetGuildInfo("player")
            rankIndex = Readable(rankIndex)
            if type(rankIndex) == "number" then return rankIndex <= 1 end
        end
        return IsRosterOfficer(playerName)
    end

    -- Dado um nome (possivelmente só "Bollha"), procura no roster pelo
    -- nome completo ("Bollha Tall"). Retorna nil se não achar.
    local function FindFullNameInRoster(name)
        if not name then return nil end
        local key = NormKey(name)
        if not key then return nil end
        -- Match exato primeiro
        if guildSet[key] then return guildSet[key] end
        -- Match por primeiro nome: procura quem tem o mesmo primeiro nome
        for rk, fullName in pairs(guildSet) do
            if FirstName(fullName) == key then
                return fullName
            end
        end
        return nil
    end

    -- Varre o DB de kills procurando entries que têm versão mais completa no roster
    -- e consolida usando MAX (ambas são o MESMO player, não soma).
    local function MigrateKillsToFullNames()
        for _, view in ipairs(SCORE_STORES) do
            local s = ScoreStore(view)
            local moves = {}
            for name in pairs(s.kills) do
                local fullName = FindFullNameInRoster(name)
                if fullName and fullName ~= name then
                    moves[name] = fullName
                end
            end
            for shortName, fullName in pairs(moves) do
                s.kills[fullName]  = math.max(s.kills[fullName]  or 0, s.kills[shortName]  or 0)
                s.kcount[fullName] = math.max(s.kcount[fullName] or 0, s.kcount[shortName] or 0)
                s.kills[shortName]  = nil
                s.kcount[shortName] = nil
            end
        end
    end

    -- =================================================================
    -- Sync do ranking inteiro
    -- =================================================================
    -- O REQ só traz o score de quem está online (cada um manda o próprio).
    -- Pra receber também o score de quem está offline, pedimos o ranking
    -- COMPLETO a até SYNC_PEERS membros:
    --   REQ (broadcast) -> SYNCOK:<n> (whisper, clientes v2.7+)
    --   -> SYNCREQ: (whisper pros escolhidos) -> SYNC:... (whisper, N mensagens)
    -- Merge sempre por MAX: kills só crescem, então o maior valor é o mais novo.
    -- Resets quebram essa regra, então são tratados por época:
    --   * resetAt (RESETALL de oficial): dump de outra época é descartado
    --   * epoch[nome] (resetme): época mais nova substitui, mais antiga é
    --     descartada, mesma época -> MAX

    -- Nome curto -> completo via roster, consolidando a entry curta por MAX
    local function ResolveScoreName(who)
        local full = FindFullNameInRoster(who)
        if not full or full == who then return who end
        for _, view in ipairs(SCORE_STORES) do
            local s = ScoreStore(view)
            if s.kills[who] or s.kcount[who] then
                s.kills[full]  = math.max(s.kills[full]  or 0, s.kills[who]  or 0)
                s.kcount[full] = math.max(s.kcount[full] or 0, s.kcount[who] or 0)
                s.kills[who], s.kcount[who] = nil, nil
            end
        end
        local ep = GnomeHunterDB.epoch
        if ep[who] then
            ep[full] = math.max(ep[full] or 0, ep[who])
            ep[who] = nil
        end
        return full
    end

    local function MergeScore(store, who, pts, kc)
        store.kills[who]  = math.max(store.kills[who]  or 0, pts)
        store.kcount[who] = math.max(store.kcount[who] or 0, kc)
    end

    local function MergeSyncEntry(view, who, pts, kc, ep)
        local known = GnomeHunterDB.epoch[who] or 0
        if ep < known then return end  -- valor de antes do resetme do dono
        if ep > known then
            -- Dono zerou depois do que eu sei: os valores antigos não valem mais
            GnomeHunterDB.epoch[who] = ep
            for _, v in ipairs(SCORE_STORES) do
                local s = ScoreStore(v)
                s.kills[who], s.kcount[who] = 0, 0
            end
        end
        MergeScore(ScoreStore(view), who, pts, kc)
    end

    -- Dump do ranking: SYNC:view:weekId:resetAt:nome,pts,kc,ep;nome,pts,kc,ep;...
    -- Nomes com `,` `;` ou `:` quebram o protocolo (são separadores).
    -- Nomes de WoW não deveriam ter esses chars, mas DB pode ter residuo de versões
    -- antigas ou corrupção. Rejeita aqui e loga pra saber se está acontecendo.
    local skippedSyncEntries = 0
    local function BuildSyncMessages()
        EnsureWeek()
        local msgs = {}
        for _, view in ipairs(SCORE_STORES) do
            local s = ScoreStore(view)
            local header = ("SYNC:%s:%d:%d:"):format(
                view, GnomeHunterDB.weekly.weekId, GnomeHunterDB.resetAt or 0)
            local buf, len = {}, #header
            for name, pts in pairs(s.kills) do
                local kc = s.kcount[name] or 0
                local ep = GnomeHunterDB.epoch[name] or 0
                local hasAny = pts > 0 or kc > 0 or ep > 0
                if hasAny then
                    if string.find(name, "[,;:]") then
                        skippedSyncEntries = skippedSyncEntries + 1
                    else
                        local entry = ("%s,%d,%d,%d"):format(name, pts, kc, ep)
                        if len + #entry + 1 > SYNC_MSG_MAX and #buf > 0 then
                            msgs[#msgs + 1] = header .. table.concat(buf, ";")
                            buf, len = {}, #header
                        end
                        buf[#buf + 1] = entry
                        len = len + #entry + 1
                    end
                end
            end
            if #buf > 0 then msgs[#msgs + 1] = header .. table.concat(buf, ";") end
        end
        return msgs
    end

    -- [sender] = GetTime() do último dump enviado. Mapa cresce por target único,
    -- então periodicamente removemos entradas mais velhas que 10 * SYNC_COOLDOWN.
    local lastDumpTo = {}
    local lastDumpToCleanupAt = 0
    local function CleanupDumpTo()
        local now = GetTime() or 0
        if now - lastDumpToCleanupAt < 600 then return end  -- cleanup a cada 10min
        lastDumpToCleanupAt = now
        local staleBefore = now - (SYNC_COOLDOWN * 10)
        for k, t in pairs(lastDumpTo) do
            if t < staleBefore then lastDumpTo[k] = nil end
        end
    end
    local function SendFullRanking(target)
        if type(target) ~= "string" or target == "" then return end
        local now = GetTime()
        if lastDumpTo[target] and now - lastDumpTo[target] < SYNC_COOLDOWN then return end
        lastDumpTo[target] = now
        CleanupDumpTo()
        for i, msg in ipairs(BuildSyncMessages()) do
            if C_Timer and C_Timer.After then
                C_Timer.After((i - 1) * SYNC_SEND_GAP, function() Whisper(msg, target) end)
            else
                Whisper(msg, target)
            end
        end
    end

    local function KnownPlayersCount()
        local n = 0
        for _, pts in pairs(GnomeHunterDB.kills) do
            if pts > 0 then n = n + 1 end
        end
        return n
    end

    -- nil = não estou coletando; tabela = [sender] = { n, officer }
    local syncCandidates

    -- Pede score de todos online (REQ) e, em seguida, o ranking completo
    -- aos melhores candidatos: oficiais primeiro (propagam o resetAt), depois
    -- quem conhece mais players.
    local function StartFullSync()
        if not IsInGuild() then return end
        Broadcast("REQ:" .. (playerName or ""))
        -- Já coletando (sync repetido / retry do login): o timer pendente escolhe
        if syncCandidates or not (C_Timer and C_Timer.After) then return end
        syncCandidates = {}
        C_Timer.After(SYNC_PICK_DELAY, function()
            local list = {}
            for sender, c in pairs(syncCandidates or {}) do
                list[#list + 1] = { sender = sender, n = c.n, officer = c.officer }
            end
            syncCandidates = nil
            table.sort(list, function(a, b)
                if a.officer ~= b.officer then return a.officer end
                return a.n > b.n
            end)
            for i = 1, math.min(SYNC_PEERS, #list) do
                Whisper("SYNCREQ:", list[i].sender)
            end
        end)
    end

    -- Zera o próprio score (semanal e geral) com época nova, pra que o MAX
    -- dos outros clientes não traga o valor antigo de volta
    local function ResetMyScore()
        if not playerName then return end
        for _, view in ipairs(SCORE_STORES) do
            ScoreStore(view).kills[playerName]  = 0
            ScoreStore(view).kcount[playerName] = 0
        end
        local ep = ServerNow()
        GnomeHunterDB.epoch[playerName] = ep
        EnsureWeek()
        Broadcast(("SYNC:all:%d:%d:%s,0,0,%d"):format(
            GnomeHunterDB.weekly.weekId, GnomeHunterDB.resetAt or 0, playerName, ep))
        BroadcastMyScore()  -- clientes antigos zeram via SCORE (sobrescrita)
        Print("Sua contagem foi zerada.")
        RefreshRankFrame()
    end

    -- =================================================================
    -- Alerta de bounty na área
    -- =================================================================
    local function AlertBountyNearby(label, key)
        if not GnomeHunterDB.opts.bountyAlerts then return end
        key = key or label
        if not key then return end
        key = string.lower(key)
        local now = GetTime()
        if lastAlertAt[key] and (now - lastAlertAt[key]) < ALERT_COOLDOWN then return end
        lastAlertAt[key] = now

        local msg = "BOUNTY NA ÁREA: " .. label
        Print("|cFFFF2020>>>|r |cFFFFD100" .. msg .. "|r |cFFFF2020<<<|r")
        if RaidNotice_AddMessage and RaidWarningFrame then
            local info = (ChatTypeInfo and ChatTypeInfo["RAID_WARNING"]) or { r = 1, g = 0.82, b = 0 }
            pcall(RaidNotice_AddMessage, RaidWarningFrame, msg, info)
        end
        if PlaySound then
            pcall(PlaySound, 8959, "Master")
        end
    end

    -- =================================================================
    -- Scan de unit
    -- =================================================================
    local function ScanUnit(unit)
        if type(unit) ~= "string" then return end
        if not Readable(UnitExists(unit)) then return end
        if not Readable(UnitIsPlayer(unit)) then return end
        local guid = Readable(UnitGUID(unit))
        if type(guid) ~= "string" then return end
        local name = Readable(GetFullName(unit))   -- pega "First Last" no Forever
        if type(name) == "string" and name ~= "" then
            guidName[guid] = name
        end
        local loc, englishRace = UnitRace(unit)
        englishRace = Readable(englishRace) or Readable(loc)
        if englishRace then
            guidRace[guid] = englishRace
        end
        if GetGuildInfo then
            local gname = Readable(GetGuildInfo(unit))
            if type(gname) == "string" and gname ~= "" then
                guidGuild[guid] = gname
            end
        end
        if UnitLevel then
            local lvl = Readable(UnitLevel(unit))
            if type(lvl) == "number" and lvl > 0 then
                guidLevel[guid] = lvl
            end
        end
        if UnitClass then
            local _, englishClass = UnitClass(unit)
            englishClass = Readable(englishClass)
            if type(englishClass) == "string" and englishClass ~= "" then
                guidClass[guid] = englishClass
            end
        end

        -- Alerta de player bounty (match tolerante: "Xulu" bate em "Xulu-Brulesca")
        local b = GnomeHunterDB.bounty
        if b and b.name and type(name) == "string"
           and NameMatchesBounty(name, b.name) then
            AlertBountyNearby(name, "p:" .. name)
        end
        -- Alerta de guild bounty
        local gb = GnomeHunterDB.guildBounty
        if gb and gb.name and guidGuild[guid]
           and string.lower(guidGuild[guid]) == string.lower(gb.name) then
            AlertBountyNearby("<" .. gb.name .. "> " .. (name or ""), "g:" .. guidGuild[guid])
        end
    end

    -- =================================================================
    -- Registro de kill
    -- =================================================================
    -- =================================================================
    -- Detector de echo do anúncio
    --
    -- Depois de SafeChat(msg, "GUILD"), armamos uma espera pelo echo da
    -- própria mensagem via CHAT_MSG_GUILD. Se chegar em 3s, sucesso. Se não,
    -- auto-fallback pro editbox (opts.announceAutoEdit = true) ou só printa
    -- aviso pro usuário rodar `/gnomo post edit` manual.
    -- =================================================================
    local pendingEcho = nil  -- { msg, sentAt, timer }
    local ECHO_TIMEOUT = 3.0
    local ANNOUNCE_FAILURES_MAX = 50
    local announceWarningShownAt = -math.huge  -- throttle do aviso no chat local

    -- Registra a falha no DB pra análise futura (/gnomo diag).
    -- SEM print por default, SEM popup. No máximo um aviso compacto a cada 5min.
    local function LogAnnounceFailure(msg)
        local log = GnomeHunterDB.announceFailures
        local entry = {
            at = ServerNow(),
            msg = string.sub(tostring(msg or ""), 1, 100),
            sendChatHooked = (_G.SendChatMessage ~= ORIGINAL_SendChatMessage),
        }
        log[#log + 1] = entry
        while #log > ANNOUNCE_FAILURES_MAX do table.remove(log, 1) end

        -- Opt-in: só abre editbox se o usuário habilitou /gnomo autoedit
        if GnomeHunterDB.opts.announceAutoEdit and ChatFrame_OpenChat then
            ChatFrame_OpenChat("/g " .. msg)
            return
        end

        -- Aviso compacto no chat local, throttled pra não floodar (5min)
        local now = (GetTime and GetTime()) or 0
        if now - announceWarningShownAt >= 300 then
            announceWarningShownAt = now
            Print("|cFF888888(kill announce nao chegou no /g. Use '/gnomo diag' pra diagnosticar.)|r")
        end
    end

    local function WaitForAnnounceEcho(msg)
        pendingEcho = {
            msg = msg,
            sentAt = (GetTime and GetTime()) or 0,
            fired = false,
        }
        if not (C_Timer and C_Timer.After) then return end
        local myEcho = pendingEcho
        C_Timer.After(ECHO_TIMEOUT, function()
            if myEcho.fired then return end
            if pendingEcho ~= myEcho then return end
            myEcho.fired = true
            pendingEcho = nil
            LogAnnounceFailure(myEcho.msg)
        end)
    end

    -- Chamado pelo handler CHAT_MSG_GUILD quando chega msg na guild.
    -- Se for a msg que estamos esperando (match exato OU prefixo), marca sucesso.
    local function NoteGuildChatEcho(msg, author)
        if not pendingEcho or pendingEcho.fired then return end
        if author ~= playerName then return end  -- só o meu próprio echo conta
        -- SafeChat escapa | por ||. O echo volta já desescapado, então
        -- compara direto com o msg original guardado em pendingEcho.msg
        -- que ainda não foi escapado.
        if msg == pendingEcho.msg then
            pendingEcho.fired = true
            pendingEcho = nil
        end
    end

    local function RegisterKill(victimName, victimRace, victimGuild, victimLevel, victimClass)
        if type(playerName) ~= "string" or playerName == "" then
            -- Guard: se playerName ainda não foi resolvido, não dá pra atribuir
            -- GnomeHunterDB.kills[nil/""] sem lançar erro Lua. Pode acontecer
            -- em PARTY_KILL disparado logo após PLAYER_LOGIN.
            return
        end
        EnsureEntry(playerName)

        local pb = GnomeHunterDB.bounty
        local gb = GnomeHunterDB.guildBounty
        local isGnome = (victimRace == "Gnome")
        local isPlayerBounty = pb and pb.name and victimName
            and NameMatchesBounty(victimName, pb.name)
        local isGuildBounty = gb and gb.name and victimGuild
            and string.lower(victimGuild) == string.lower(gb.name)

        local pts = 0
        if isGnome then pts = pts + 1 end
        if isPlayerBounty then pts = pts + BOUNTY_BONUS end
        if isGuildBounty then pts = pts + GUILD_BONUS end
        if pts == 0 then return end

        EnsureWeek()
        TickEvents()  -- atualiza activeEventId antes de incrementar
        EnsureEntry(playerName)
        for _, view in ipairs(SCORE_STORES) do
            local s = ScoreStore(view)
            s.kills[playerName]  = (s.kills[playerName]  or 0) + pts
            s.kcount[playerName] = (s.kcount[playerName] or 0) + 1
        end
        local w = GnomeHunterDB.weekly

        -- Se há evento ativo, também incrementa o store dele
        local activeId = GnomeHunterDB.activeEventId
        local activeEvent = activeId and GnomeHunterDB.events[activeId]
        if activeEvent and IsEventActiveNow(activeId) then
            activeEvent.kills[playerName]  = (activeEvent.kills[playerName]  or 0) + pts
            activeEvent.kcount[playerName] = (activeEvent.kcount[playerName] or 0) + 1
        else
            activeId = nil  -- não há evento válido pra esse kill
        end

        -- Append no kill log local (histórico individual).
        -- 'guild' é nome da guild do alvo (nil quando sem guild). Usado pelo
        -- BuildStatsReport para o Top 3 Guilds Inimigas da aba Stats.
        AppendKillLog({
            at      = ServerNow(),
            pts     = pts,
            race    = victimRace,
            class   = victimClass,
            guild   = victimGuild,
            victim  = victimName,
            lvl     = victimLevel,
            eventId = activeId,
        })

        -- mensagem por prioridade
        local tag
        if isPlayerBounty then
            tag = "|cFFFFD100BOUNTY ABATIDO:|r "
        elseif isGuildBounty and not isGnome then
            tag = ("|cFFFF8000Inimigo de <%s>:|r "):format(gb.name)
        elseif isGuildBounty then
            tag = ("|cFFFF2020Gnomo de <%s>:|r "):format(gb.name)
        else
            tag = "|cFFFF2020Gnomo abatido:|r "
        end
        Print(tag .. (victimName or "?") .. ("|cFF00FF00 (+%d pt)|r"):format(pts)
              .. (" - semana: %d kills / %d pts | geral: %d kills / %d pts"):format(
                  w.kcount[playerName], w.kills[playerName],
                  GnomeHunterDB.kcount[playerName], GnomeHunterDB.kills[playerName]))

        -- IMPORTANTE: SafeChat PRIMEIRO, antes dos broadcasts addon-channel.
        -- Em alguns clientes, chamar vários SendAddonMessage no mesmo frame
        -- parece competir com SendChatMessage por rate-limit do cliente, o que
        -- explica "funciona pra alguns, não pra outros". Enviar o chat antes
        -- maximiza a chance de ele passar.
        if GnomeHunterDB.opts.announce and IsInGuild() then
            local me = playerName or "Alguém"
            local target = victimName or "um inimigo"
            local lvlTag = (type(victimLevel) == "number" and victimLevel > 0)
                and (" [lvl %d]"):format(victimLevel) or ""
            local msg
            if isPlayerBounty then
                msg = ("BOUNTY ABATIDO! %s matou %s%s (+%d pts)"):format(me, target, lvlTag, pts)
            elseif isGuildBounty and not isGnome then
                msg = ("%s abateu %s%s de <%s> (+%d pt)"):format(me, target, lvlTag, gb.name, pts)
            elseif isGuildBounty then
                msg = ("%s abateu um gnomo de <%s>: %s%s (+%d pts)"):format(me, gb.name, target, lvlTag, pts)
            else
                msg = ("%s abateu o gnomo %s%s (+%d pt)"):format(me, target, lvlTag, pts)
            end
            GnomeHunterDB.lastKillAnnouncement = msg
            -- IGUAL v2.6.0 (que funciona pro Capixaba): chama SendChatMessage
            -- DIRETO, sem pcall, sem wrapper. Teoria: o pcall ao redor do
            -- SendChatMessage em contexto de event handler (PARTY_KILL) pode
            -- estar triggando algum filtro do server que não triggra em slash.
            -- Único escape de | é feito aqui mesmo.
            local safeMsg = msg:gsub("|", "||")
            SendChatMessage(safeMsg, "GUILD")
            WaitForAnnounceEcho(msg)
        end

        -- Diag v2.9.2 confirmou que o SafeChat de slash funciona mas o SafeChat
        -- dentro de PARTY_KILL falha pra alguns. Hipótese: múltiplos
        -- SendAddonMessage no mesmo frame competem com SendChatMessage por
        -- rate-limit do cliente. Diferindo os broadcasts pro próximo frame
        -- (C_Timer.After(0) ou OnUpdate), o SendChatMessage fica sozinho
        -- no frame do PARTY_KILL, maximizando a chance de passar.
        if C_Timer and C_Timer.After then
            C_Timer.After(0, function()
                BroadcastMyScore()
                if activeId then
                    BroadcastMyEventScore(activeId)
                end
            end)
        else
            BroadcastMyScore()
            if activeId then
                BroadcastMyEventScore(activeId)
            end
        end
    end

    -- =================================================================
    -- Ranking
    -- =================================================================
    -- view: "week" (semanal), "event" (evento ativo/último) ou "all" (geral)
    local function BuildRankingList(view)
        local store = ScoreStore(view)
        if view == "week" then EnsureWeek() end
        local filter = GnomeHunterDB.opts.guildOnly
        -- Etapa 1: resolve cada entry do DB para o nome mais completo (via roster)
        --          e coalesce duplicatas usando MAX (não soma) - ambas representam o
        --          mesmo player, então pegar o maior valor é o correto.
        local resolved = {}  -- fullName -> { pts, kcount }
        for name, pts in pairs(store.kills) do
            local resolvedName = FindFullNameInRoster(name) or name
            local r = resolved[resolvedName]
            if not r then
                r = { pts = 0, kcount = 0 }
                resolved[resolvedName] = r
            end
            r.pts    = math.max(r.pts,    pts)
            r.kcount = math.max(r.kcount, store.kcount[name] or pts)
        end
        -- Etapa 2: filtra por guild e monta a lista final.
        -- No semanal/evento, quem tem 0 pontos não aparece (exceto você).
        local list = {}
        for name, r in pairs(resolved) do
            local key = NormKey(name)
            local hideZero = (view == "week" or view == "event")
            local hasScore = not hideZero or r.pts > 0 or key == playerKey
            if hasScore and ((not filter) or (key and guildSet[key]) or key == playerKey) then
                table.insert(list, { name = name, count = r.pts, kills = r.kcount })
            end
        end
        -- Ordena por pontos DESC; empate = kills brutos DESC
        table.sort(list, function(a, b)
            if a.count ~= b.count then return a.count > b.count end
            return a.kills > b.kills
        end)
        return list
    end

    local function MyRankAndScore(view)
        local list = BuildRankingList(view)
        local store = ScoreStore(view)
        local myPos = 0
        for i, e in ipairs(list) do
            if e.name == playerName then myPos = i; break end
        end
        return myPos,
               store.kills[playerName]  or 0,
               store.kcount[playerName] or 0
    end

    local function ShowRankingChat(view)
        view = view or "week"
        Print(("=== RANKING DE GNOMICÍDIO - %s ==="):format(string.upper(ViewLabel(view))))
        if view == "week" then
            Print("Zera em " .. FormatDuration(SecondsToWeeklyReset()) .. " (terça 12:00)")
        end
        local list = BuildRankingList(view)
        if #list == 0 then
            Print("Nenhum gnomo abatido ainda. Vai lá!")
            return
        end
        for i, entry in ipairs(list) do
            if i > 20 then break end
            Print(("%d. %s - %d kills (%d pts)"):format(i, entry.name, entry.kills, entry.count))
        end
    end

    -- Envia o ranking no chat da guild (uma linha por entrada, até top 10)
    -- Delay de 0.3s entre mensagens para o server não reordenar
    local function PublishRankingToGuild(top, view)
        view = view or "week"
        if not IsInGuild() then
            Print("Você não está em uma guild.")
            return
        end
        top = math.floor(tonumber(top) or 10)
        if top < 1 then top = 1 end
        if top > MAX_PUBLISH then top = MAX_PUBLISH end
        local list = BuildRankingList(view)
        if #list == 0 then
            Print("Nada para publicar ainda.")
            return
        end

        local pb = GnomeHunterDB.bounty
        local gb = GnomeHunterDB.guildBounty
        local lines = {}
        if view == "week" then
            table.insert(lines, ("=== GnomeHunter - Ranking Semanal (zera em %s) ==="):format(
                FormatDuration(SecondsToWeeklyReset())))
        else
            table.insert(lines, "=== GnomeHunter - Ranking Geral ===")
        end
        if pb and pb.name then
            table.insert(lines, ("Bounty: %s (%s) - vale +%d pts"):format(
                pb.name, pb.race or "?", BOUNTY_BONUS))
        end
        if gb and gb.name then
            table.insert(lines, ("Guild Bounty: <%s> - vale +%d pt por kill"):format(
                gb.name, GUILD_BONUS))
        end
        local n = math.min(top, #list)
        for i = 1, n do
            local e = list[i]
            table.insert(lines, ("%d. %s - %d pts (%d kills)"):format(i, e.name, e.count, e.kills))
        end

        -- WoW Forever bloqueia SendChatMessage chamado de dentro de callbacks
        -- assíncronos (C_Timer.After, OnUpdate, event handlers) como proteção
        -- anti-bot. Mandar via C_Timer resultava em todas as mensagens serem
        -- silenciosamente descartadas. Enviamos tudo no MESMO frame da chamada
        -- original (que é hardware event do slash command / clique do botão).
        for _, line in ipairs(lines) do
            SafeChat(line, "GUILD")
        end
        Print(("Ranking %s publicado no chat da guild (top %d)."):format(ViewLabel(view), n))
    end

    -- =================================================================
    -- Estatísticas (breakdowns do killLog local)
    -- =================================================================
    -- UnitClass() devolve englishClass em MAIUSCULAS; mapeia pra PT pra UI.
    -- Classes desconhecidas caem no fallback (nome original).
    local CLASS_PT = {
        WARRIOR = "Guerreiro", PALADIN = "Paladino", HUNTER = "Caçador",
        ROGUE   = "Ladino",    PRIEST  = "Sacerdote", SHAMAN = "Xamã",
        MAGE    = "Mago",      WARLOCK = "Bruxo",     DRUID  = "Druida",
        DEATHKNIGHT = "DK",    MONK    = "Monge",     DEMONHUNTER = "Demon Hunter",
    }

    -- Nome amigável de raça (UI). Nomes inglês crus funcionam ok, mas Gnome
    -- é tratado à parte por ser o alvo principal (excluído do top 3).
    local function RaceLabel(race)
        return race or "?"
    end
    local function ClassLabel(class)
        if not class then return "?" end
        return CLASS_PT[class] or class
    end

    -- Monta breakdowns do killLog.
    --   opts.topN       - quantos no topo (default 3)
    --   opts.excludeRace - raça a ignorar nos topRaces (ex: "Gnome")
    -- Retorna:
    --   { totalKills, totalPts, uniquePlayers,
    --     topRaces   = {{name, count, pts}, ...}
    --     topClasses = {{name, count, pts}, ...}  -- name é englishClass
    --     topGuilds  = {{name, count, pts}, ...}
    --     byPeriod   = {manha, tarde, noite, madrugada}  -- hora BRT }
    local function BuildStatsReport(log, opts)
        log = log or {}
        opts = opts or {}
        local topN = opts.topN or 3
        local excludeRace = opts.excludeRace
        local report = {
            totalKills = 0, totalPts = 0, uniquePlayers = 0,
            topRaces = {}, topClasses = {}, topGuilds = {},
            byPeriod = { manha = 0, tarde = 0, noite = 0, madrugada = 0 },
        }
        local byRace, byClass, byGuild = {}, {}, {}
        local uniq = {}
        local function bump(bucket, key, pts)
            local b = bucket[key]
            if not b then b = { count = 0, pts = 0 }; bucket[key] = b end
            b.count = b.count + 1
            b.pts   = b.pts   + (pts or 0)
        end
        for _, k in ipairs(log) do
            report.totalKills = report.totalKills + 1
            report.totalPts   = report.totalPts   + (k.pts or 0)
            if type(k.victim) == "string" and k.victim ~= "" then
                uniq[k.victim] = true
            end
            if k.race and k.race ~= "" and (not excludeRace or k.race ~= excludeRace) then
                bump(byRace, k.race, k.pts)
            end
            if k.class and k.class ~= "" then
                bump(byClass, k.class, k.pts)
            end
            if k.guild and k.guild ~= "" then
                bump(byGuild, k.guild, k.pts)
            end
            if type(k.at) == "number" then
                local brt = k.at + BRT_OFFSET
                local h = math.floor((brt % 86400) / 3600)
                if     h < 6  then report.byPeriod.madrugada = report.byPeriod.madrugada + 1
                elseif h < 12 then report.byPeriod.manha     = report.byPeriod.manha     + 1
                elseif h < 18 then report.byPeriod.tarde     = report.byPeriod.tarde     + 1
                else               report.byPeriod.noite     = report.byPeriod.noite     + 1
                end
            end
        end
        local n = 0
        for _ in pairs(uniq) do n = n + 1 end
        report.uniquePlayers = n

        local function topList(bucket)
            local arr = {}
            for k, v in pairs(bucket) do
                arr[#arr + 1] = { name = k, count = v.count, pts = v.pts }
            end
            table.sort(arr, function(a, b)
                if a.count ~= b.count then return a.count > b.count end
                return (a.pts or 0) > (b.pts or 0)
            end)
            local out = {}
            for i = 1, math.min(topN, #arr) do out[i] = arr[i] end
            return out
        end
        report.topRaces   = topList(byRace)
        report.topClasses = topList(byClass)
        report.topGuilds  = topList(byGuild)
        return report
    end

    -- =================================================================
    -- GUI
    -- =================================================================
    local function MakeTexture(parent, r, g, b, a)
        local tex = parent:CreateTexture(nil, "ARTWORK")
        tex:SetColorTexture(r, g, b, a or 1)
        return tex
    end

    local function RefreshBountyText()
        if not bountyPlayerText then return end
        local pb = GnomeHunterDB.bounty
        if pb and pb.name then
            bountyPlayerText:SetText(("|cFFFFFFFF%s|r |cFFAAAAAA(%s)|r  |cFF00FF00+%d|r"):format(
                pb.name, pb.race or "?", BOUNTY_BONUS))
        else
            bountyPlayerText:SetText("|cFF666666(sem bounty de player)|r")
        end

        local gb = GnomeHunterDB.guildBounty
        if gb and gb.name then
            bountyGuildText:SetText(("|cFFFFFFFF<%s>|r  |cFF00FF00+%d|r"):format(gb.name, GUILD_BONUS))
        else
            bountyGuildText:SetText("|cFF666666(sem bounty de guild)|r")
        end
    end

    RefreshRankFrame = function()
        if not rankFrame or not rankFrame:IsShown() then return end
        RefreshBountyText()
        if guildCheck then guildCheck:SetChecked(GnomeHunterDB.opts.guildOnly) end
        if alertCheck then alertCheck:SetChecked(GnomeHunterDB.opts.bountyAlerts) end
        if announceCheck then announceCheck:SetChecked(GnomeHunterDB.opts.announce) end

        local view = GnomeHunterDB.opts.rankView
        EnsureWeek()
        TickEvents()  -- atualiza activeEventId antes do refresh

        -- abas Semanal / Geral / Evento: a ativa fica com highlight travado
        if tabWeek and tabAll and tabEvent then
            tabWeek:UnlockHighlight(); tabAll:UnlockHighlight(); tabEvent:UnlockHighlight()
            if tabStats then tabStats:UnlockHighlight() end
            if view == "week" then
                tabWeek:LockHighlight()
            elseif view == "event" then
                tabEvent:LockHighlight()
            elseif view == "stats" then
                if tabStats then tabStats:LockHighlight() end
            else
                tabAll:LockHighlight()
            end
        end

        -- badge do estado do evento (à direita das tabs) - só na aba Evento,
        -- pra não quebrar o layout em Semanal/Geral/Stats quando um texto grande
        -- como "CANCELADO" empurra os botões de admin pra fora do frame.
        local displayEvent = GetDisplayEvent()
        if eventStateBadge then
            if view ~= "event" or not displayEvent then
                eventStateBadge:SetText("")
            elseif displayEvent.cancelled then
                eventStateBadge:SetText("|cFFFF4040CANCELADO|r")
            elseif displayEvent.finished then
                eventStateBadge:SetText("|cFFAAAAAAencerrado|r")
            elseif IsEventActiveNow(displayEvent.id) then
                eventStateBadge:SetText(("|cFF40FF40%s|r"):format(FormatDuration(displayEvent.endAt - ServerNow())))
            else
                eventStateBadge:SetText(("|cFFFFA040em %s|r"):format(FormatDuration(displayEvent.startAt - ServerNow())))
            end
        end

        if footerHint then
            if view == "stats" then
                local logN = #(GnomeHunterDB.killLog or {})
                footerHint:SetText(("|cFF888888Dados do seu killLog local (%d entradas, max %d)|r"):format(
                    logN, KILLLOG_MAX))
            elseif view == "week" then
                footerHint:SetText(("Semanal zera em |cFFFFD100%s|r (terça 12:00)"):format(
                    FormatDuration(SecondsToWeeklyReset())))
            elseif view == "event" and displayEvent then
                if IsEventActiveNow(displayEvent.id) then
                    footerHint:SetText(("Evento |cFFFFD100'%s'|r - termina em |cFFFFD100%s|r"):format(
                        displayEvent.name, FormatDuration(displayEvent.endAt - ServerNow())))
                elseif displayEvent.finished then
                    footerHint:SetText(("Último evento: |cFFFFD100'%s'|r (encerrado)"):format(displayEvent.name))
                elseif displayEvent.cancelled then
                    footerHint:SetText(("Último evento: |cFFFFD100'%s'|r (cancelado)"):format(displayEvent.name))
                else
                    footerHint:SetText(("Evento |cFFFFD100'%s'|r - inicia em |cFFFFD100%s|r"):format(
                        displayEvent.name, FormatDuration(displayEvent.startAt - ServerNow())))
                end
            elseif view == "event" then
                footerHint:SetText("|cFF888888Nenhum evento registrado|r")
            else
                footerHint:SetText("/gnomo help  -  comandos")
            end
        end

        -- score / rank do player
        local myPos, myScore, myKills = MyRankAndScore(view)
        if scoreLabel then
            local lbl = "Geral:"
            if view == "week"  then lbl = "Semana:" end
            if view == "event" then lbl = "Evento:" end
            scoreLabel:SetText(lbl)
        end
        if scoreText then
            scoreText:SetText(("|cFFFFD100%d|r kills |cFFAAAAAA(%d pts)|r"):format(myKills, myScore))
        end
        if rankText then
            if myPos > 0 then
                rankText:SetText("Rank |cFFFFD100#" .. myPos .. "|r")
            else
                rankText:SetText("|cFF808080Rank -|r")
            end
        end

        -- botões de bounty/reset/evento só aparecem para oficiais
        local officer = IsGuildOfficer()
        for _, btn in ipairs({ btnSetBounty, btnSetGuildBounty, btnClearBounty, btnReset }) do
            btn:SetShown(officer)
        end
        -- Botões de criar/cancelar evento só na aba Evento (pra não disputar
        -- espaço com o badge "CANCELADO" e empurrar botões pra fora do frame).
        if btnCreateEvent then btnCreateEvent:SetShown(officer and view == "event") end
        if btnCancelEvent then
            local hasActive = GnomeHunterDB.activeEventId
                and GnomeHunterDB.events[GnomeHunterDB.activeEventId]
                and not GnomeHunterDB.events[GnomeHunterDB.activeEventId].finished
                and not GnomeHunterDB.events[GnomeHunterDB.activeEventId].cancelled
            btnCancelEvent:SetShown(officer and hasActive and view == "event")
        end
        -- Help ocupa o lugar do Reset quando ele está escondido
        btnHelp:ClearAllPoints()
        btnHelp:SetPoint("LEFT", officer and btnReset or btnPublish, "RIGHT", 4, 0)

        if view == "stats" then
            -- Esconde o ranking normal e mostra o painel de stats.
            for i = 1, #rankLines do rankLines[i]:Hide() end
            if rhRight then rhRight:Hide() end
            if statsPanel then
                statsPanel:Show()
                -- Toggle Meu|Guild: só Meu é clicável enquanto Fase 2 (sync agregado)
                -- não existe. Guild stays disabled com tooltip explicando.
                if tabScopeMine then
                    tabScopeMine:UnlockHighlight()
                    tabScopeMine:LockHighlight()  -- sempre ativo visual por enquanto
                end
                local log = GnomeHunterDB.killLog or {}
                local report = BuildStatsReport(log, { topN = 3, excludeRace = "Gnome" })
                statsCardKills.value:SetText(("|cFFFFD100%d|r"):format(report.totalKills))
                statsCardKills.label:SetText("kills")
                statsCardPlayers.value:SetText(("|cFFFFD100%d|r"):format(report.uniquePlayers))
                statsCardPlayers.label:SetText("players unicos")
                statsCardPts.value:SetText(("|cFFFFD100%d|r"):format(report.totalPts))
                statsCardPts.label:SetText("pontos")
                statsPanel:FillSection(statsSecRaces,   report.topRaces,   RaceLabel)
                statsPanel:FillSection(statsSecClasses, report.topClasses, ClassLabel)
                statsPanel:FillSection(statsSecGuilds,  report.topGuilds,  function(n) return "<" .. n .. ">" end)
            end
        else
            if statsPanel then statsPanel:Hide() end
            if rhRight then rhRight:Show() end
            -- lista
            local list = BuildRankingList(view)
            for i = 1, #rankLines do
                local line = rankLines[i]
                local entry = list[i]
                if entry then
                    local medal
                    if i == 1 then medal = "|cFFFFD100"      -- ouro
                    elseif i == 2 then medal = "|cFFC0C0C0"  -- prata
                    elseif i == 3 then medal = "|cFFCD7F32"  -- bronze
                    else medal = "|cFF888888" end
                    local nameColor = (entry.name == playerName) and "|cFFFFFF00" or "|cFFEEEEEE"
                    local scoreColor = (entry.name == playerName) and "|cFFFFD100" or "|cFFCCCCCC"
                    line.left:SetText(("%s#%d|r  %s%s|r"):format(medal, i, nameColor, entry.name))
                    line.right:SetText(("%s%d|r |cFF888888(%d)|r"):format(scoreColor, entry.kills, entry.count))
                    if entry.name == playerName then
                        line.bg:Show()
                    else
                        line.bg:Hide()
                    end
                    line:Show()
                else
                    line:Hide()
                end
            end
        end
    end

    -- button helper (botão estilo azul do WoW)
    local function MakeButton(parent, label, w, h)
        local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
        b:SetSize(w, h)
        b:SetText(label)
        return b
    end

    local function BuildGUI()
        if rankFrame then return end

        rankFrame = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
        rankFrame:SetSize(360, 616)
        rankFrame:SetScale(1.15)  -- amplia todo o conteúdo proporcionalmente
        rankFrame:SetPoint("CENTER")
        rankFrame:SetFrameStrata("DIALOG")
        if rankFrame.SetBackdrop then
            rankFrame:SetBackdrop({
                bgFile   = "Interface\\Buttons\\WHITE8X8",
                edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                tile = false, tileSize = 16, edgeSize = 14,
                insets = { left = 4, right = 4, top = 4, bottom = 4 }
            })
            rankFrame:SetBackdropColor(0.06, 0.04, 0.04, 0.96)
            rankFrame:SetBackdropBorderColor(0.4, 0.1, 0.1, 1)
        end
        rankFrame:SetMovable(true)
        rankFrame:EnableMouse(true)
        rankFrame:RegisterForDrag("LeftButton")
        rankFrame:SetScript("OnDragStart", function(s) s:StartMoving() end)
        rankFrame:SetScript("OnDragStop",  function(s) s:StopMovingOrSizing() end)

        -- HEADER (banner vermelho)
        local header = MakeTexture(rankFrame, 0.35, 0.06, 0.06, 1)
        header:SetPoint("TOPLEFT", 6, -6)
        header:SetPoint("TOPRIGHT", -6, -6)
        header:SetHeight(42)

        local headerShine = MakeTexture(rankFrame, 0.7, 0.15, 0.15, 0.4)
        headerShine:SetPoint("TOPLEFT", header, "TOPLEFT", 0, 0)
        headerShine:SetPoint("TOPRIGHT", header, "TOPRIGHT", 0, 0)
        headerShine:SetHeight(20)

        local titleIcon = rankFrame:CreateTexture(nil, "OVERLAY")
        titleIcon:SetSize(28, 28)
        titleIcon:SetPoint("LEFT", header, "LEFT", 10, 0)
        titleIcon:SetTexture("Interface\\Icons\\INV_Misc_Head_Gnome_01")
        titleIcon:SetTexCoord(0.07, 0.93, 0.07, 0.93)

        local title = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        title:SetPoint("LEFT", titleIcon, "RIGHT", 8, 0)
        title:SetText("|cFFFFD100CAÇADA AOS GNOMOS|r")

        local versionTag = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        versionTag:SetPoint("BOTTOMLEFT", titleIcon, "BOTTOMRIGHT", 8, -4)
        versionTag:SetText("v" .. VERSION)

        -- Close button
        local close = CreateFrame("Button", nil, rankFrame)
        close:SetSize(22, 22)
        close:SetPoint("TOPRIGHT", -8, -10)
        local closeText = close:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        closeText:SetPoint("CENTER")
        closeText:SetText("|cFFFFAAAAX|r")
        close:SetScript("OnEnter", function(s) closeText:SetText("|cFFFF2020X|r") end)
        close:SetScript("OnLeave", function(s) closeText:SetText("|cFFFFAAAAX|r") end)
        close:SetScript("OnClick", function() rankFrame:Hide() end)

        -- SCORE CARD
        local scoreCard = MakeTexture(rankFrame, 0.10, 0.08, 0.08, 1)
        scoreCard:SetPoint("TOPLEFT", 10, -56)
        scoreCard:SetPoint("TOPRIGHT", -10, -56)
        scoreCard:SetHeight(44)

        scoreLabel = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        scoreLabel:SetPoint("LEFT", scoreCard, "LEFT", 12, 0)
        scoreLabel:SetText("Semana:")

        scoreText = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        scoreText:SetPoint("LEFT", scoreLabel, "RIGHT", 6, 0)
        scoreText:SetText("0 pts")

        rankText = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        rankText:SetPoint("RIGHT", scoreCard, "RIGHT", -12, 0)
        rankText:SetText("Rank -")

        -- BOUNTY CARD
        local bountyCard = MakeTexture(rankFrame, 0.12, 0.06, 0.02, 1)
        bountyCard:SetPoint("TOPLEFT", 10, -104)
        bountyCard:SetPoint("TOPRIGHT", -10, -104)
        bountyCard:SetHeight(80)

        local bountyBar = MakeTexture(rankFrame, 0.55, 0.25, 0.05, 1)
        bountyBar:SetPoint("TOPLEFT", bountyCard, "TOPLEFT", 0, 0)
        bountyBar:SetPoint("TOPRIGHT", bountyCard, "TOPRIGHT", 0, 0)
        bountyBar:SetHeight(18)

        local bountyTitle = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        bountyTitle:SetPoint("LEFT", bountyBar, "LEFT", 8, 0)
        bountyTitle:SetText("|cFFFFFFFFBOUNTY DA SEMANA|r")

        -- linha do player
        local pbIcon = rankFrame:CreateTexture(nil, "OVERLAY")
        pbIcon:SetSize(12, 12)
        pbIcon:SetPoint("TOPLEFT", bountyCard, "TOPLEFT", 12, -24)
        pbIcon:SetTexture("Interface\\Icons\\INV_Misc_GroupNeedMore")
        pbIcon:SetTexCoord(0.07, 0.93, 0.07, 0.93)

        local pbLabel = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        pbLabel:SetPoint("LEFT", pbIcon, "RIGHT", 6, 0)
        pbLabel:SetText("|cFFFFD100Player:|r")

        bountyPlayerText = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        bountyPlayerText:SetPoint("LEFT", pbLabel, "RIGHT", 4, 0)
        bountyPlayerText:SetPoint("RIGHT", bountyCard, "RIGHT", -10, 0)
        bountyPlayerText:SetJustifyH("LEFT")
        bountyPlayerText:SetText("|cFF666666(sem bounty)|r")

        -- linha da guild
        local gbIcon = rankFrame:CreateTexture(nil, "OVERLAY")
        gbIcon:SetSize(12, 12)
        gbIcon:SetPoint("TOPLEFT", bountyCard, "TOPLEFT", 12, -44)
        gbIcon:SetTexture("Interface\\Icons\\INV_Misc_Tournaments_banner_Scourge")
        gbIcon:SetTexCoord(0.07, 0.93, 0.07, 0.93)

        local gbLabel = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        gbLabel:SetPoint("LEFT", gbIcon, "RIGHT", 6, 0)
        gbLabel:SetText("|cFFFFD100Guild:|r")

        bountyGuildText = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        bountyGuildText:SetPoint("LEFT", gbLabel, "RIGHT", 4, 0)
        bountyGuildText:SetPoint("RIGHT", bountyCard, "RIGHT", -10, 0)
        bountyGuildText:SetJustifyH("LEFT")
        bountyGuildText:SetText("|cFF666666(sem bounty)|r")

        -- botões de bounty (só aparecem para oficiais)
        btnSetBounty = MakeButton(rankFrame, "Player", 70, 20)
        btnSetBounty:SetPoint("TOPLEFT", bountyCard, "BOTTOMLEFT", 6, 2)
        btnSetBounty:SetScript("OnClick", function()
            if not IsGuildOfficer() then return end
            StaticPopup_Show("GNOMEHUNTER_SETBOUNTY")
        end)

        btnSetGuildBounty = MakeButton(rankFrame, "Guild", 70, 20)
        btnSetGuildBounty:SetPoint("LEFT", btnSetBounty, "RIGHT", 4, 0)
        btnSetGuildBounty:SetScript("OnClick", function()
            if not IsGuildOfficer() then return end
            StaticPopup_Show("GNOMEHUNTER_SETGUILDBOUNTY")
        end)

        btnClearBounty = MakeButton(rankFrame, "Clear", 70, 20)
        btnClearBounty:SetPoint("LEFT", btnSetGuildBounty, "RIGHT", 4, 0)
        btnClearBounty:SetScript("OnClick", function()
            if not IsGuildOfficer() then return end
            StaticPopup_Show("GNOMEHUNTER_CLEARBOUNTY")
        end)

        -- OPTIONS
        guildCheck = CreateFrame("CheckButton", nil, rankFrame, "UICheckButtonTemplate")
        guildCheck:SetSize(22, 22)
        guildCheck:SetPoint("TOPLEFT", 12, -220)
        local cl = guildCheck:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        cl:SetPoint("LEFT", guildCheck, "RIGHT", 2, 0)
        cl:SetText("Só membros da guild")
        guildCheck:SetChecked(GnomeHunterDB.opts.guildOnly)
        guildCheck:SetScript("OnClick", function(s)
            GnomeHunterDB.opts.guildOnly = s:GetChecked() and true or false
            ScheduleRosterRefresh()  -- request + releitura com delay
            RefreshRankFrame()
        end)

        alertCheck = CreateFrame("CheckButton", nil, rankFrame, "UICheckButtonTemplate")
        alertCheck:SetSize(22, 22)
        alertCheck:SetPoint("TOPLEFT", 12, -242)
        local al = alertCheck:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        al:SetPoint("LEFT", alertCheck, "RIGHT", 2, 0)
        al:SetText("Avisar quando bounty aparecer")
        alertCheck:SetChecked(GnomeHunterDB.opts.bountyAlerts)
        alertCheck:SetScript("OnClick", function(s)
            GnomeHunterDB.opts.bountyAlerts = s:GetChecked() and true or false
        end)

        announceCheck = CreateFrame("CheckButton", nil, rankFrame, "UICheckButtonTemplate")
        announceCheck:SetSize(22, 22)
        announceCheck:SetPoint("TOPLEFT", 12, -264)
        local anl = announceCheck:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        anl:SetPoint("LEFT", announceCheck, "RIGHT", 2, 0)
        anl:SetText("Anunciar kills na guild")
        announceCheck:SetChecked(GnomeHunterDB.opts.announce)
        announceCheck:SetScript("OnClick", function(s)
            GnomeHunterDB.opts.announce = s:GetChecked() and true or false
        end)

        -- RANKING HEADER
        local rankHeader = MakeTexture(rankFrame, 0.18, 0.03, 0.03, 1)
        rankHeader:SetPoint("TOPLEFT", 10, -294)
        rankHeader:SetPoint("TOPRIGHT", -10, -294)
        rankHeader:SetHeight(20)

        -- abas Semanal / Geral no lugar do título "TOP KILLERS"
        local function SetView(v)
            GnomeHunterDB.opts.rankView = v
            RefreshRankFrame()
        end
        tabWeek = MakeButton(rankFrame, "Semanal", 62, 18)
        tabWeek:SetPoint("LEFT", rankHeader, "LEFT", 4, 0)
        tabWeek:SetScript("OnClick", function() SetView("week") end)

        tabAll = MakeButton(rankFrame, "Geral", 48, 18)
        tabAll:SetPoint("LEFT", tabWeek, "RIGHT", 2, 0)
        tabAll:SetScript("OnClick", function() SetView("all") end)

        tabEvent = MakeButton(rankFrame, "Evento", 56, 18)
        tabEvent:SetPoint("LEFT", tabAll, "RIGHT", 2, 0)
        tabEvent:SetScript("OnClick", function() SetView("event") end)

        tabStats = MakeButton(rankFrame, "Stats", 46, 18)
        tabStats:SetPoint("LEFT", tabEvent, "RIGHT", 2, 0)
        tabStats:SetScript("OnClick", function() SetView("stats") end)
        tabStats:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Estatisticas")
            GameTooltip:AddLine("Breakdowns do seu killLog local: top racas, classes, guilds inimigas", 0.8, 0.8, 0.8, true)
            GameTooltip:Show()
        end)
        tabStats:SetScript("OnLeave", function() GameTooltip:Hide() end)
        tabEvent:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            local e = GetDisplayEvent()
            if e then
                GameTooltip:AddLine(e.name)
                GameTooltip:AddLine(("%s -> %s"):format(FormatBRT(e.startAt), FormatBRT(e.endAt)), 0.8, 0.8, 0.8)
                if e.cancelled then
                    GameTooltip:AddLine("Cancelado", 1, 0.4, 0.4)
                elseif e.finished then
                    GameTooltip:AddLine("Encerrado", 0.7, 0.7, 0.7)
                elseif IsEventActiveNow(e.id) then
                    GameTooltip:AddLine(("Ativo - acaba em %s"):format(FormatDuration(e.endAt - ServerNow())), 0.4, 1, 0.4)
                else
                    GameTooltip:AddLine(("Comeca em %s"):format(FormatDuration(e.startAt - ServerNow())), 1, 0.65, 0.3)
                end
            else
                GameTooltip:AddLine("Nenhum evento registrado")
                GameTooltip:AddLine("Oficiais podem criar via botao '+ Novo' ou /gnomo event create", 0.7, 0.7, 0.7)
            end
            GameTooltip:Show()
        end)
        tabEvent:SetScript("OnLeave", function() GameTooltip:Hide() end)

        -- badge pequeno à direita das tabs (ATIVO / AGENDADO / ENCERRADO)
        eventStateBadge = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        eventStateBadge:SetPoint("LEFT", tabStats, "RIGHT", 6, 0)
        eventStateBadge:SetText("")

        -- Botões de criar/cancelar evento (só oficial, à direita do badge)
        btnCreateEvent = MakeButton(rankFrame, "+ Novo", 56, 18)
        btnCreateEvent:SetPoint("LEFT", eventStateBadge, "RIGHT", 6, 0)
        btnCreateEvent:SetScript("OnClick", ShowCreateEventFrame)
        btnCreateEvent:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Criar um novo evento")
            GameTooltip:AddLine("Oficiais apenas - hora de Brasilia (BRT)", 0.8, 0.8, 0.8)
            GameTooltip:Show()
        end)
        btnCreateEvent:SetScript("OnLeave", function() GameTooltip:Hide() end)
        btnCreateEvent:Hide()  -- RefreshRankFrame controla visibilidade

        btnCancelEvent = MakeButton(rankFrame, "Cancelar", 62, 18)
        btnCancelEvent:SetPoint("LEFT", btnCreateEvent, "RIGHT", 2, 0)
        btnCancelEvent:SetScript("OnClick", function()
            StaticPopup_Show("GNOMEHUNTER_CANCELEVENT")
        end)
        btnCancelEvent:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Cancelar o evento ativo")
            GameTooltip:AddLine("Oficiais apenas", 0.8, 0.8, 0.8)
            GameTooltip:Show()
        end)
        btnCancelEvent:SetScript("OnLeave", function() GameTooltip:Hide() end)
        btnCancelEvent:Hide()

        rhRight = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        rhRight:SetPoint("RIGHT", rankHeader, "RIGHT", -10, 0)
        rhRight:SetText("|cFFFFD100KILLS|r |cFF888888(pts)|r")

        -- RANKING LINES
        wipe(rankLines)
        for i = 1, 15 do
            local lineFrame = CreateFrame("Frame", nil, rankFrame)
            lineFrame:SetPoint("TOPLEFT", 10, -318 - (i - 1) * 16)
            lineFrame:SetPoint("TOPRIGHT", -10, -318 - (i - 1) * 16)
            lineFrame:SetHeight(16)

            local bg = MakeTexture(lineFrame, 0.35, 0.25, 0.05, 0.25)
            bg:SetAllPoints()
            bg:Hide()
            lineFrame.bg = bg

            local left = lineFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            left:SetPoint("LEFT", 8, 0)
            left:SetJustifyH("LEFT")
            lineFrame.left = left

            local right = lineFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            right:SetPoint("RIGHT", -8, 0)
            right:SetJustifyH("RIGHT")
            lineFrame.right = right

            rankLines[i] = lineFrame
        end

        -- STATS PANEL (aba Stats): ocupa a mesma área das rankLines.
        -- Fica escondido quando view != "stats" e é mostrado em vez do ranking.
        statsPanel = CreateFrame("Frame", nil, rankFrame)
        statsPanel:SetPoint("TOPLEFT", 10, -318)
        statsPanel:SetPoint("TOPRIGHT", -10, -318)
        statsPanel:SetHeight(240)
        statsPanel:Hide()

        -- Toggle Meu|Guild no topo direito do painel (Guild desabilitado por ora)
        tabScopeMine = MakeButton(statsPanel, "Meu", 44, 16)
        tabScopeMine:SetPoint("TOPRIGHT", -52, 0)
        tabScopeMine:SetScript("OnClick", function()
            GnomeHunterDB.opts.statsScope = "mine"
            RefreshRankFrame()
        end)

        tabScopeGuild = MakeButton(statsPanel, "Guild", 48, 16)
        tabScopeGuild:SetPoint("LEFT", tabScopeMine, "RIGHT", 2, 0)
        tabScopeGuild:Disable()
        tabScopeGuild:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Em breve")
            GameTooltip:AddLine("Fase 2: dados agregados da guild via sync entre clientes", 0.8, 0.8, 0.8, true)
            GameTooltip:Show()
        end)
        tabScopeGuild:SetScript("OnLeave", function() GameTooltip:Hide() end)

        -- 3 cards grandes no topo: KILLS, PLAYERS, PTS
        local function MakeStatCard(xOff)
            local card = CreateFrame("Frame", nil, statsPanel)
            card:SetSize(108, 36)
            card:SetPoint("TOPLEFT", xOff, -22)
            local bg = MakeTexture(card, 0.12, 0.06, 0.06, 1)
            bg:SetAllPoints()
            local border = MakeTexture(card, 0.35, 0.1, 0.1, 1)
            border:SetPoint("TOPLEFT", -1, 1); border:SetPoint("BOTTOMRIGHT", 1, -1)
            border:SetDrawLayer("ARTWORK", -1)
            local value = card:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
            value:SetPoint("TOP", 0, -3)
            value:SetText("0")
            local label = card:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
            label:SetPoint("BOTTOM", 0, 3)
            label:SetText("--")
            card.value, card.label = value, label
            return card
        end
        statsCardKills   = MakeStatCard(0)
        statsCardPlayers = MakeStatCard(113)
        statsCardPts     = MakeStatCard(226)

        -- Seção com título + 3 linhas (medalhas ouro/prata/bronze)
        local MEDAL_COLOR = { "|cFFFFD100", "|cFFC0C0C0", "|cFFCD7F32" }
        local MEDAL = { "1.", "2.", "3." }
        local function MakeStatSection(yOff, headerText)
            local header = statsPanel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
            header:SetPoint("TOPLEFT", 0, yOff)
            header:SetText("|cFFFF8C40" .. headerText .. "|r")
            local lines = {}
            for i = 1, 3 do
                local ln = statsPanel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                ln:SetPoint("TOPLEFT", 12, yOff - 14 - (i - 1) * 13)
                ln:SetPoint("TOPRIGHT", -12, yOff - 14 - (i - 1) * 13)
                ln:SetJustifyH("LEFT")
                ln:SetText("")
                lines[i] = ln
            end
            return { header = header, lines = lines }
        end
        statsSecRaces   = MakeStatSection(-72,  "TOP 3 RAÇAS (sem Gnome)")
        statsSecClasses = MakeStatSection(-138, "TOP 3 CLASSES")
        statsSecGuilds  = MakeStatSection(-204, "TOP 3 GUILDS INIMIGAS")
        statsSecRaces.MEDAL_COLOR = MEDAL_COLOR
        statsSecRaces.MEDAL = MEDAL

        -- Helper usado em RefreshRankFrame pra preencher uma seção (racas/classes/guilds).
        -- Expõe no statsPanel pra reuso.
        statsPanel.FillSection = function(_, section, items, labelFn)
            for i = 1, 3 do
                local ln = section.lines[i]
                local item = items and items[i]
                if item then
                    local color = MEDAL_COLOR[i] or "|cFF888888"
                    local labelText = labelFn and labelFn(item.name) or item.name
                    ln:SetText(("%s%s %s|r  |cFFCCCCCC- %d kills|r"):format(
                        color, MEDAL[i], labelText, item.count))
                else
                    ln:SetText("|cFF555555--|r")
                end
            end
        end

        -- BOTTOM BUTTONS (4 botões de 78px, gap 4px -> 78*4 + 4*3 = 324, cabe em 340 internos)
        local btnSync = MakeButton(rankFrame, "Sync", 78, 22)
        btnSync:SetPoint("BOTTOMLEFT", 10, 12)
        btnSync:SetScript("OnClick", function()
            if IsInGuild() then
                StartFullSync()
                Broadcast("BOUNTYREQ:")
                Broadcast("GBREQ:")
                ScheduleRosterRefresh()
                Print("Sincronizando com a guild...")
            else
                Print("Você não está em uma guild.")
            end
        end)

        btnPublish = MakeButton(rankFrame, "Publicar", 78, 22)
        btnPublish:SetPoint("LEFT", btnSync, "RIGHT", 4, 0)
        btnPublish:SetScript("OnClick", function()
            StaticPopup_Show("GNOMEHUNTER_PUBLISH", string.lower(ViewLabel(GnomeHunterDB.opts.rankView)))
        end)
        btnPublish:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Enviar ranking no chat da guild")
            GameTooltip:AddLine("Top 10 da aba selecionada + bounties ativos", 0.8, 0.8, 0.8)
            GameTooltip:Show()
        end)
        btnPublish:SetScript("OnLeave", function() GameTooltip:Hide() end)

        btnReset = MakeButton(rankFrame, "Reset", 78, 22)
        btnReset:SetPoint("LEFT", btnPublish, "RIGHT", 4, 0)
        btnReset:SetScript("OnClick", function()
            if not IsGuildOfficer() then
                Print("Só oficiais podem resetar o ranking da guild.")
                return
            end
            StaticPopup_Show("GNOMEHUNTER_RESETALL")
        end)
        btnReset:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Zerar ranking da GUILD INTEIRA")
            GameTooltip:AddLine("Só oficiais podem acionar", 0.8, 0.8, 0.8)
            GameTooltip:AddLine("Essa ação não pode ser desfeita", 1, 0.3, 0.3)
            GameTooltip:Show()
        end)
        btnReset:SetScript("OnLeave", function() GameTooltip:Hide() end)

        btnHelp = MakeButton(rankFrame, "Help", 78, 22)
        btnHelp:SetPoint("LEFT", btnReset, "RIGHT", 4, 0)
        btnHelp:SetScript("OnClick", function()
            Print("Digite |cFFFFD100/gnomo help|r no chat para ver todos os comandos.")
        end)

        -- Hint no rodapé
        footerHint = rankFrame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        footerHint:SetPoint("BOTTOM", 0, 40)
        footerHint:SetText("/gnomo help  -  comandos")

        rankFrame:Hide()
    end

    local function ToggleGUI()
        if not rankFrame then BuildGUI() end
        if rankFrame:IsShown() then
            rankFrame:Hide()
        else
            ScheduleRosterRefresh()  -- pede fresh antes de mostrar
            RefreshRankFrame()
            rankFrame:Show()
        end
    end

    -- =================================================================
    -- Minimap button
    -- =================================================================
    local minimapButton

    -- Raio dinâmico: meio-minimap + offset pra ficar FORA da borda do minimap
    local function GetMinimapRadius()
        local w = Minimap and Minimap:GetWidth() or 140
        return (w / 2) + 10
    end

    local function placeMinimapButton(btn, angle)
        btn:ClearAllPoints()
        local r = GetMinimapRadius()
        btn:SetPoint("CENTER", Minimap, "CENTER",
            math.cos(angle) * r,
            math.sin(angle) * r)
    end

    local function BuildMinimapButton()
        if minimapButton or not Minimap then return end
        local btn = CreateFrame("Button", "GnomeHunterMinimapButton", Minimap)
        btn:SetSize(31, 31)
        btn:SetFrameStrata("MEDIUM")
        btn:SetFrameLevel(8)
        btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        btn:RegisterForDrag("LeftButton")
        btn:SetMovable(true)

        local icon = btn:CreateTexture(nil, "BACKGROUND")
        icon:SetSize(20, 20)
        icon:SetPoint("CENTER")
        icon:SetTexture("Interface\\Icons\\INV_Misc_Head_Gnome_01")
        icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
        btn.icon = icon

        local border = btn:CreateTexture(nil, "OVERLAY")
        border:SetSize(53, 53)
        border:SetPoint("TOPLEFT")
        border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")

        btn:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")

        btn:SetScript("OnClick", function(_, mouseButton)
            if mouseButton == "RightButton" then
                GnomeHunterDB.opts.bountyAlerts = not GnomeHunterDB.opts.bountyAlerts
                Print("Alertas de bounty: " .. (GnomeHunterDB.opts.bountyAlerts and "ON" or "OFF"))
                RefreshRankFrame()
            else
                ToggleGUI()
            end
        end)

        btn:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_LEFT")
            GameTooltip:AddLine("|cFFFF8000GnomeHunter|r v"..VERSION)
            EnsureWeek()
            local w = GnomeHunterDB.weekly
            GameTooltip:AddLine(("Semana: |cFFFFD100%d|r kills (|cFFAAAAAA%d pts|r)"):format(
                w.kcount[playerName] or 0, w.kills[playerName] or 0), 1, 1, 1)
            GameTooltip:AddLine(("Geral: |cFFFFD100%d|r kills (|cFFAAAAAA%d pts|r)"):format(
                GnomeHunterDB.kcount[playerName] or 0, GnomeHunterDB.kills[playerName] or 0), 1, 1, 1)
            GameTooltip:AddLine("Semanal zera em " .. FormatDuration(SecondsToWeeklyReset()), 0.6, 0.6, 0.6)
            local pb = GnomeHunterDB.bounty
            if pb and pb.name then
                GameTooltip:AddLine(("Bounty: %s (+%d pts)"):format(pb.name, BOUNTY_BONUS), 1, 0.82, 0)
            end
            local gb = GnomeHunterDB.guildBounty
            if gb and gb.name then
                GameTooltip:AddLine(("Guild bounty: <%s> (+%d pt)"):format(gb.name, GUILD_BONUS), 1, 0.82, 0)
            end
            if not (pb and pb.name) and not (gb and gb.name) then
                GameTooltip:AddLine("Sem bounty ativo", 0.6, 0.6, 0.6)
            end
            -- Evento em exibição
            local ev = GetDisplayEvent()
            if ev then
                if IsEventActiveNow(ev.id) then
                    GameTooltip:AddLine(("Evento ATIVO: %s (acaba em %s)"):format(
                        ev.name, FormatDuration(ev.endAt - ServerNow())), 0.4, 1, 0.4)
                elseif ev.finished then
                    GameTooltip:AddLine(("Ultimo evento: %s (encerrado)"):format(ev.name), 0.7, 0.7, 0.7)
                elseif ev.cancelled then
                    GameTooltip:AddLine(("Ultimo evento: %s (cancelado)"):format(ev.name), 1, 0.4, 0.4)
                else
                    GameTooltip:AddLine(("Evento: %s (inicia em %s)"):format(
                        ev.name, FormatDuration(ev.startAt - ServerNow())), 1, 0.65, 0.3)
                end
            end
            GameTooltip:AddLine(("Alertas: %s"):format(GnomeHunterDB.opts.bountyAlerts and "ON" or "OFF"), 0.8, 0.8, 0.8)
            GameTooltip:AddLine(" ")
            GameTooltip:AddLine("Clique esq: abre ranking", 0.7, 0.7, 0.7)
            GameTooltip:AddLine("Clique dir: liga/desliga alertas", 0.7, 0.7, 0.7)
            GameTooltip:AddLine("Arrastar: mover o botão", 0.5, 0.5, 0.5)
            GameTooltip:Show()
        end)
        btn:SetScript("OnLeave", function() GameTooltip:Hide() end)

        btn:SetScript("OnDragStart", function(self)
            self:SetScript("OnUpdate", function()
                local mx, my = GetCursorPosition()
                -- GetCenter() do Minimap vem no espaço de coordenadas DELE,
                -- então o cursor precisa ser convertido pela escala efetiva do Minimap
                local scale = Minimap:GetEffectiveScale() or 1
                mx, my = mx / scale, my / scale
                local cx, cy = Minimap:GetCenter()
                if cx and cy then
                    local angle = math.atan2(my - cy, mx - cx)
                    GnomeHunterDB.minimap.angle = angle
                    placeMinimapButton(self, angle)  -- usa GetMinimapRadius()
                end
            end)
        end)
        btn:SetScript("OnDragStop", function(self)
            self:SetScript("OnUpdate", nil)
        end)

        placeMinimapButton(btn, GnomeHunterDB.minimap.angle or 0.45)
        btn:SetShown(not GnomeHunterDB.minimap.hide)
        minimapButton = btn
    end

    local function ToggleMinimapButton()
        GnomeHunterDB.minimap.hide = not GnomeHunterDB.minimap.hide
        if minimapButton then
            minimapButton:SetShown(not GnomeHunterDB.minimap.hide)
        end
        Print("Botão do minimap: " .. (GnomeHunterDB.minimap.hide and "oculto" or "visível"))
    end

    -- =================================================================
    -- Bounty (set/clear) com timestamp para evitar wipe no relogin
    -- =================================================================
    local function SetBounty(name, race, setBy)
        if not name or name == "" then return end
        race = race or "Gnome"
        GnomeHunterDB.bounty = {
            name  = name,
            race  = race,
            setBy = setBy or playerName or "?",
            setAt = time(),
        }
        wipe(lastAlertAt)
        Print(("|cFFFFD100Bounty definido:|r %s (%s) +%d pts  [por %s]"):format(
            name, race, BOUNTY_BONUS, GnomeHunterDB.bounty.setBy))
        RefreshRankFrame()
    end

    local function ClearBounty()
        GnomeHunterDB.bounty = nil
        GnomeHunterDB.bountyClearedAt = time()
        wipe(lastAlertAt)
        Print("|cFFFFD100Bounty de player removido.|r")
        RefreshRankFrame()
    end

    local function SetGuildBounty(gname, setBy)
        if not gname or gname == "" then return end
        GnomeHunterDB.guildBounty = {
            name  = gname,
            setBy = setBy or playerName or "?",
            setAt = time(),
        }
        wipe(lastAlertAt)
        Print(("|cFFFFD100Guild bounty definido:|r <%s> +%d pt  [por %s]"):format(
            gname, GUILD_BONUS, GnomeHunterDB.guildBounty.setBy))
        RefreshRankFrame()
    end

    local function ClearGuildBounty()
        GnomeHunterDB.guildBounty = nil
        GnomeHunterDB.guildBountyClearedAt = time()
        wipe(lastAlertAt)
        Print("|cFFFFD100Guild bounty removido.|r")
        RefreshRankFrame()
    end

    -- =================================================================
    -- Eventos: cria, cancela e anuncia
    -- =================================================================
    AnnounceEventStart = function(e)
        if not IsInGuild() then return end
        local msg = (">> Evento '%s' comecou! Vale ate %s (contagem exclusiva deste evento no ranking)"):format(
            e.name, FormatBRT(e.endAt))
        SafeChat(msg, "GUILD")
    end

    AnnounceEventEnd = function(e)
        if not IsInGuild() then return end
        -- Procura o vencedor nos agregados do evento
        local topName, topPts, topKcnt = nil, -1, 0
        for name, pts in pairs(e.kills or {}) do
            if pts > topPts then
                topName, topPts, topKcnt = name, pts, (e.kcount and e.kcount[name]) or 0
            end
        end
        local msg
        if topName and topPts > 0 then
            msg = (">> Evento '%s' encerrado! Campeao: %s com %d kills (%d pts)"):format(
                e.name, topName, topKcnt, topPts)
        else
            msg = (">> Evento '%s' encerrado sem kills registrados."):format(e.name)
        end
        SafeChat(msg, "GUILD")
    end  -- AnnounceEventEnd

    -- Verifica mudança de estado do evento e dispara anúncio quando necessário.
    -- Chamada periodicamente pelo ticker + no login + nos handlers de rede.
    TickEvents = function()
        local change, e = PollActiveEvent()
        if change == "started" then
            AnnounceEventStart(e)
        elseif change == "ended" then
            AnnounceEventEnd(e)
        end
    end

    -- Cria evento (chamador já validou que é oficial). startAt é unix UTC.
    -- durationH é em horas (número positivo). name já veio truncado e validado.
    -- Retorna o eventId ou nil + razão.
    local function CreateEvent(name, startAt, durationH, setBy)
        if type(name) ~= "string" or name == "" then
            return nil, "Nome obrigatório."
        end
        if #name > EVENT_NAME_MAX_LEN then
            name = string.sub(name, 1, EVENT_NAME_MAX_LEN)
        end
        if type(startAt) ~= "number" or type(durationH) ~= "number" then
            return nil, "Datahora ou duração inválidas."
        end
        if durationH <= 0 or durationH > EVENT_MAX_DURATION_H then
            return nil, ("Duração deve ser entre 0 e %d horas."):format(EVENT_MAX_DURATION_H)
        end
        local endAt = startAt + math.floor(durationH * 3600)
        if endAt <= ServerNow() then
            return nil, "Evento já estaria encerrado (verifique a data/hora)."
        end
        local id = NewEventId()
        local e = {
            id      = id,
            name    = name,
            startAt = startAt,
            endAt   = endAt,
            setBy   = setBy or playerName or "?",
            setAt   = ServerNow(),
            kills   = {},
            kcount  = {},
        }
        GnomeHunterDB.events[id] = e
        table.insert(GnomeHunterDB.eventHistoryIds, id)
        PruneEventHistory()
        -- Se um outro evento ainda estava marcado como ativo, cancela — só 1 por vez.
        if GnomeHunterDB.activeEventId and GnomeHunterDB.activeEventId ~= id then
            local old = GnomeHunterDB.events[GnomeHunterDB.activeEventId]
            if old and not old.finished then
                old.cancelled = true
                GnomeHunterDB.eventCancelsAt[old.id] = ServerNow()
            end
            GnomeHunterDB.activeEventId = nil
        end
        Print(("|cFFFFD100Evento criado:|r '%s' (%s -> %s)"):format(
            e.name, FormatBRT(e.startAt), FormatBRT(e.endAt)))
        TickEvents()  -- em caso de start imediato
        return id
    end

    local function CancelEvent(id)
        local e = id and GnomeHunterDB.events[id]
        if not e then return false end
        e.cancelled = true
        GnomeHunterDB.eventCancelsAt[id] = ServerNow()
        if GnomeHunterDB.activeEventId == id then
            GnomeHunterDB.activeEventId = nil
            GnomeHunterDB.lastEventId = id
        end
        Print(("|cFFFFD100Evento '%s' cancelado.|r"):format(e.name or id))
        return true
    end

    -- =================================================================
    -- Static popups (dialogs seguros do Blizzard)
    -- No retail moderno (Forever) a propriedade é EditBox; na vanilla era editBox.
    -- =================================================================
    local function PopupEditBox(popup)
        if not popup then return nil end
        return popup.editBox
            or popup.EditBox
            or (popup.GetEditBox and popup:GetEditBox())
            or (popup:GetName() and _G[popup:GetName() .. "EditBox"])
    end
    local function PopupPrimaryButton(popup)
        if not popup then return nil end
        if popup.button1 then return popup.button1 end
        if popup.Buttons and popup.Buttons[1] then return popup.Buttons[1] end
        if popup.GetButton then
            local ok, btn = pcall(popup.GetButton, popup, 1)
            if ok and btn then return btn end
        end
        if popup:GetName() then return _G[popup:GetName() .. "Button1"] end
        return nil
    end

    StaticPopupDialogs["GNOMEHUNTER_SETBOUNTY"] = {
        text = "Nome do bounty (jogador da Aliança):",
        button1 = "Set", button2 = CANCEL,
        hasEditBox = 1, maxLetters = 32,
        OnAccept = function(self)
            local eb = PopupEditBox(self)
            local n = eb and eb:GetText()
            if n and n ~= "" then
                SetBounty(n, "Gnome", playerName)
                BroadcastBounty()
            end
        end,
        EditBoxOnEnterPressed = function(self)
            local btn = PopupPrimaryButton(self:GetParent())
            if btn then btn:Click() end
        end,
        EditBoxOnEscapePressed = function(self) self:GetParent():Hide() end,
        OnShow = function(self)
            local eb = PopupEditBox(self)
            if eb then eb:SetFocus() end
        end,
        timeout = 0, whileDead = 1, hideOnEscape = 1, preferredIndex = 3,
    }

    StaticPopupDialogs["GNOMEHUNTER_SETGUILDBOUNTY"] = {
        text = "Nome da guild inimiga:",
        button1 = "Set", button2 = CANCEL,
        hasEditBox = 1, maxLetters = 40,
        OnAccept = function(self)
            local eb = PopupEditBox(self)
            local n = eb and eb:GetText()
            if n and n ~= "" then
                SetGuildBounty(n, playerName)
                BroadcastGuildBounty()
            end
        end,
        EditBoxOnEnterPressed = function(self)
            local btn = PopupPrimaryButton(self:GetParent())
            if btn then btn:Click() end
        end,
        EditBoxOnEscapePressed = function(self) self:GetParent():Hide() end,
        OnShow = function(self)
            local eb = PopupEditBox(self)
            if eb then eb:SetFocus() end
        end,
        timeout = 0, whileDead = 1, hideOnEscape = 1, preferredIndex = 3,
    }

    StaticPopupDialogs["GNOMEHUNTER_CLEARBOUNTY"] = {
        text = "Limpar bounties ativos?",
        button1 = "Limpar", button2 = CANCEL,
        OnAccept = function()
            if GnomeHunterDB.bounty then
                ClearBounty()
                BroadcastBountyClear()
            end
            if GnomeHunterDB.guildBounty then
                ClearGuildBounty()
                BroadcastGuildBountyClear()
            end
        end,
        timeout = 0, whileDead = 1, hideOnEscape = 1, preferredIndex = 3,
    }

    StaticPopupDialogs["GNOMEHUNTER_RESETME"] = {
        text = "Zerar seu próprio score (semanal e geral)?",
        button1 = "Sim", button2 = CANCEL,
        OnAccept = function()
            ResetMyScore()
        end,
        timeout = 0, whileDead = 1, hideOnEscape = 1, preferredIndex = 3,
    }

    StaticPopupDialogs["GNOMEHUNTER_RESETALL"] = {
        text = "|cFFFF2020ATENÇÃO:|r zerar o score de TODA a guild?\nEssa ação é irreversível.",
        button1 = "Zerar tudo", button2 = CANCEL,
        OnAccept = function()
            if not IsGuildOfficer() then return end
            local at = time()
            -- zera localmente (geral + semanal)
            GnomeHunterDB.kills  = {}
            GnomeHunterDB.kcount = {}
            wipe(GnomeHunterDB.weekly.kills)
            wipe(GnomeHunterDB.weekly.kcount)
            if playerName then EnsureEntry(playerName) end
            GnomeHunterDB.resetAt = at
            Print("|cFFFFD100Ranking zerado para toda a guild.|r")
            -- broadcast para a guild
            Broadcast("RESETALL:" .. at)
            RefreshRankFrame()
        end,
        timeout = 0, whileDead = 1, hideOnEscape = 1, preferredIndex = 3,
    }

    -- =================================================================
    -- Frame customizado "Criar Evento" (StaticPopup só suporta 1 EditBox)
    -- =================================================================
    local createEventFrame
    ShowCreateEventFrame = function()
        if not IsGuildOfficer() then
            Print("Só oficiais podem criar eventos.")
            return
        end
        if createEventFrame then
            createEventFrame:Show()
            createEventFrame.editName:SetFocus()
            return
        end

        local f = CreateFrame("Frame", "GnomeHunterCreateEventFrame", UIParent, "BackdropTemplate")
        createEventFrame = f
        f:SetSize(380, 260)
        f:SetPoint("CENTER")
        f:SetFrameStrata("DIALOG")
        f:SetMovable(true)
        f:EnableMouse(true)
        f:RegisterForDrag("LeftButton")
        f:SetScript("OnDragStart", function(s) s:StartMoving() end)
        f:SetScript("OnDragStop",  function(s) s:StopMovingOrSizing() end)
        if f.SetBackdrop then
            f:SetBackdrop({
                bgFile   = "Interface\\Buttons\\WHITE8X8",
                edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                tile = false, tileSize = 16, edgeSize = 14,
                insets = { left = 4, right = 4, top = 4, bottom = 4 }
            })
            f:SetBackdropColor(0.06, 0.04, 0.04, 0.96)
            f:SetBackdropBorderColor(0.4, 0.1, 0.1, 1)
        end

        -- Header
        local header = f:CreateTexture(nil, "ARTWORK")
        header:SetColorTexture(0.35, 0.06, 0.06, 1)
        header:SetPoint("TOPLEFT", 6, -6)
        header:SetPoint("TOPRIGHT", -6, -6)
        header:SetHeight(28)

        local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        title:SetPoint("LEFT", header, "LEFT", 10, 0)
        title:SetText("|cFFFFD100Criar Evento|r")

        local close = CreateFrame("Button", nil, f)
        close:SetSize(20, 20)
        close:SetPoint("TOPRIGHT", -8, -10)
        local closeText = close:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        closeText:SetPoint("CENTER")
        closeText:SetText("|cFFFFAAAAX|r")
        close:SetScript("OnEnter", function() closeText:SetText("|cFFFF2020X|r") end)
        close:SetScript("OnLeave", function() closeText:SetText("|cFFFFAAAAX|r") end)
        close:SetScript("OnClick", function() f:Hide() end)

        -- Aviso de fuso horário
        local tzNote = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        tzNote:SetPoint("TOP", header, "BOTTOM", 0, -6)
        tzNote:SetText("|cFFFFD100Horario de Brasilia (BRT, UTC-3)|r")

        -- Helper pra criar label + EditBox lado a lado
        local function makeField(labelText, yOffset, width, maxLetters, hint)
            local lbl = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            lbl:SetPoint("TOPLEFT", 16, yOffset)
            lbl:SetWidth(90)
            lbl:SetJustifyH("RIGHT")
            lbl:SetText(labelText)

            local eb = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
            eb:SetSize(width, 20)
            eb:SetPoint("LEFT", lbl, "RIGHT", 10, 0)
            eb:SetAutoFocus(false)
            if maxLetters then eb:SetMaxLetters(maxLetters) end
            eb:SetScript("OnEscapePressed", function(s) s:ClearFocus(); f:Hide() end)

            if hint then
                local h = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
                h:SetPoint("LEFT", eb, "RIGHT", 6, 0)
                h:SetText(hint)
            end
            return eb
        end

        f.editName = makeField("Nome:", -54, 200, EVENT_NAME_MAX_LEN)
        f.editDate = makeField("Data:", -82, 100, 10, "|cFF888888YYYY-MM-DD|r")
        f.editTime = makeField("Hora:", -110, 60, 5, "|cFF888888HH:MM|r")
        f.editDur  = makeField("Duracao:", -138, 50, 5, "|cFF888888em horas|r")

        -- Tab ordering
        f.editName:SetScript("OnTabPressed", function() f.editDate:SetFocus() end)
        f.editDate:SetScript("OnTabPressed", function() f.editTime:SetFocus() end)
        f.editTime:SetScript("OnTabPressed", function() f.editDur:SetFocus() end)
        f.editDur:SetScript("OnTabPressed",  function() f.editName:SetFocus() end)

        -- Enter em qualquer campo tenta criar
        local function tryCreate()
            local name = f.editName:GetText()
            local dstr = f.editDate:GetText()
            local tstr = f.editTime:GetText()
            local dur  = tonumber(f.editDur:GetText())
            if not name or name == "" then
                Print("|cFFFF8080Preencha o nome do evento.|r")
                f.editName:SetFocus(); return
            end
            if not dstr or dstr == "" or not tstr or tstr == "" then
                Print("|cFFFF8080Preencha data e hora (BRT).|r")
                return
            end
            local startAt = ParseBRTDateTime(dstr .. " " .. tstr)
            if not startAt then
                Print("|cFFFF8080Data/hora invalida. Use YYYY-MM-DD HH:MM.|r")
                return
            end
            if not dur or dur <= 0 then
                Print("|cFFFF8080Duracao deve ser um numero positivo de horas.|r")
                f.editDur:SetFocus(); return
            end
            local id, err = CreateEvent(name, startAt, dur, playerName)
            if not id then
                Print("|cFFFF8080" .. (err or "Erro ao criar evento") .. "|r")
                return
            end
            BroadcastEvent(id)
            f:Hide()
            RefreshRankFrame()
        end
        f.editName:SetScript("OnEnterPressed", tryCreate)
        f.editDate:SetScript("OnEnterPressed", tryCreate)
        f.editTime:SetScript("OnEnterPressed", tryCreate)
        f.editDur:SetScript("OnEnterPressed",  tryCreate)

        -- Botões
        local btnOk = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        btnOk:SetSize(100, 24)
        btnOk:SetPoint("BOTTOMRIGHT", -16, 16)
        btnOk:SetText("Criar evento")
        btnOk:SetScript("OnClick", tryCreate)

        local btnCancel = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        btnCancel:SetSize(80, 24)
        btnCancel:SetPoint("RIGHT", btnOk, "LEFT", -6, 0)
        btnCancel:SetText(CANCEL)
        btnCancel:SetScript("OnClick", function() f:Hide() end)

        -- Preenche defaults sensatos: hoje + 1h, duração 2h
        f:SetScript("OnShow", function()
            local now = ServerNow() + 3600  -- +1 hora como placeholder
            local brt = date("!*t", now + BRT_OFFSET)
            f.editName:SetText("")
            f.editDate:SetText(("%04d-%02d-%02d"):format(brt.year, brt.month, brt.day))
            f.editTime:SetText(("%02d:%02d"):format(brt.hour, brt.min))
            f.editDur:SetText("2")
            f.editName:SetFocus()
        end)

        f:Hide()  -- começa escondido; chamador chama :Show()
        f:Show()
    end

    -- Popup leve pra confirmar cancelamento do evento
    StaticPopupDialogs["GNOMEHUNTER_CANCELEVENT"] = {
        text = "Cancelar o evento ativo?",
        button1 = "Cancelar evento", button2 = CANCEL,
        OnAccept = function()
            if not IsGuildOfficer() then return end
            local id = GnomeHunterDB.activeEventId
            if id and CancelEvent(id) then
                BroadcastEventClear(id)
                RefreshRankFrame()
            end
        end,
        timeout = 0, whileDead = 1, hideOnEscape = 1, preferredIndex = 3,
    }

    StaticPopupDialogs["GNOMEHUNTER_PUBLISH"] = {
        text = "Publicar ranking %s no chat da guild? (top 10 + bounties ativos)",
        button1 = "Publicar", button2 = CANCEL,
        OnAccept = function() PublishRankingToGuild(10, GnomeHunterDB.opts.rankView) end,
        timeout = 0, whileDead = 1, hideOnEscape = 1, preferredIndex = 3,
    }

    -- =================================================================
    -- Slash handler
    -- =================================================================
    local function SlashHandler(msg)
        msg = msg or ""
        local lower = string.lower(msg)
        local cmd, rest = string.match(lower, "^(%S+)%s*(.*)$")

        if cmd == "post" or cmd == "postar" or cmd == "repost" then
            -- Reenvia o último anúncio de kill (útil se a chamada direta no
            -- PARTY_KILL caiu silenciosamente).
            local last = GnomeHunterDB.lastKillAnnouncement
            if not last then
                Print("Nenhum anuncio recente pra reenviar.")
            elseif not IsInGuild() then
                Print("Voce nao esta em uma guild.")
            elseif rest == "edit" or rest == "manual" then
                -- Abre o chat editbox com a mensagem pré-preenchida; usuário
                -- aperta Enter pra enviar. 100% hardware event, funciona mesmo
                -- se o server estiver dropando SendChatMessage de callbacks.
                if ChatFrame_OpenChat then
                    ChatFrame_OpenChat("/g " .. last)
                    Print("Mensagem carregada no chat - aperte Enter pra enviar.")
                else
                    Print("ChatFrame_OpenChat indisponível. Reenviando direto...")
                    SafeChat(last, "GUILD")
                end
            else
                SafeChat(last, "GUILD")
                Print("Reenviado: " .. last)
                Print("|cFF888888Dica: se nao aparecer no /g, use '/gnomo post edit' para abrir o chat com a mensagem pre-preenchida.|r")
            end
            return
        end

        if lower == "" or cmd == "semana" or cmd == "semanal" or cmd == "week" then
            ShowRankingChat("week")
        elseif cmd == "geral" or cmd == "all" or cmd == "total" then
            ShowRankingChat("all")
        elseif cmd == "ui" or cmd == "show" or cmd == "janela" then
            ToggleGUI()
        elseif cmd == "sync" then
            if IsInGuild() then
                StartFullSync()
                Broadcast("BOUNTYREQ:")
                Broadcast("GBREQ:")
                ScheduleRosterRefresh()
                Print("Sincronizando com a guild...")
            else
                Print("Você não está em uma guild.")
            end
        elseif cmd == "guildonly" then
            GnomeHunterDB.opts.guildOnly = not GnomeHunterDB.opts.guildOnly
            ScheduleRosterRefresh()
            Print("Filtro 'só guild': " .. (GnomeHunterDB.opts.guildOnly and "ON" or "OFF"))
            RefreshRankFrame()
        elseif cmd == "minimap" then
            ToggleMinimapButton()
        elseif cmd == "alerts" or cmd == "alertas" then
            GnomeHunterDB.opts.bountyAlerts = not GnomeHunterDB.opts.bountyAlerts
            Print("Alertas de bounty: " .. (GnomeHunterDB.opts.bountyAlerts and "ON" or "OFF"))
            RefreshRankFrame()
        elseif cmd == "announce" or cmd == "anunciar" then
            GnomeHunterDB.opts.announce = not GnomeHunterDB.opts.announce
            Print("Anunciar kills na guild: " .. (GnomeHunterDB.opts.announce and "ON" or "OFF"))
            RefreshRankFrame()
        elseif cmd == "deathannounce" or cmd == "anunciarmorte" then
            GnomeHunterDB.opts.announceDeath = not GnomeHunterDB.opts.announceDeath
            Print("Anunciar morte em open-world PvP: " .. (GnomeHunterDB.opts.announceDeath and "ON" or "OFF"))
        elseif cmd == "autoedit" then
            GnomeHunterDB.opts.announceAutoEdit = not GnomeHunterDB.opts.announceAutoEdit
            Print("Auto-abrir chat quando announce nao chegar: " ..
                (GnomeHunterDB.opts.announceAutoEdit and "ON" or "OFF"))
        elseif cmd == "testalert" then
            wipe(lastAlertAt)
            AlertBountyNearby(GnomeHunterDB.bounty and GnomeHunterDB.bounty.name or "TESTE", "test")
        elseif cmd == "bounty" then
            local orig = string.match(msg, "^%S+%s+(.*)$") or ""
            if orig == "" or string.lower(orig) == "clear" or string.lower(orig) == "limpar" then
                if IsGuildOfficer() then
                    ClearBounty()
                    BroadcastBountyClear()
                else
                    Print("Só oficiais da guild podem mexer no bounty.")
                end
            else
                if not IsGuildOfficer() then
                    Print("Só oficiais da guild podem mexer no bounty.")
                    return
                end
                -- Nome inteiro é o nome do alvo (suporta "Bollha Tall").
                -- Raça pode ser informada entre colchetes: /gnomo bounty Bollha Tall [Human]
                local bname, brace = orig, "Gnome"
                local nameWithoutRace, racePart = string.match(orig, "^(.+)%s+%[(.+)%]%s*$")
                if nameWithoutRace and racePart then
                    bname = nameWithoutRace:gsub("^%s+", ""):gsub("%s+$", "")
                    brace = racePart:gsub("^%s+", ""):gsub("%s+$", "")
                end
                SetBounty(bname, brace, playerName)
                BroadcastBounty()
            end
        elseif cmd == "guildbounty" or cmd == "gbounty" or cmd == "gb" then
            local orig = string.match(msg, "^%S+%s+(.*)$") or ""
            if orig == "" or string.lower(orig) == "clear" or string.lower(orig) == "limpar" then
                if IsGuildOfficer() then
                    ClearGuildBounty()
                    BroadcastGuildBountyClear()
                else
                    Print("Só oficiais da guild podem mexer no guild bounty.")
                end
            else
                if not IsGuildOfficer() then
                    Print("Só oficiais da guild podem mexer no guild bounty.")
                    return
                end
                SetGuildBounty(orig, playerName)
                BroadcastGuildBounty()
            end
        elseif cmd == "event" or cmd == "evento" then
            -- Parse pela string original (preserva case e o nome entre aspas)
            local origRest = string.match(msg, "^%S+%s+(.*)$") or ""
            local sub = string.match(string.lower(origRest), "^(%S+)")
            if not sub or sub == "" or sub == "help" or sub == "?" then
                Print("|cFFFFD100Comandos de evento:|r")
                Print("  /gnomo event create \"Nome do evento\" YYYY-MM-DD HH:MM <horas>")
                Print("     ex: /gnomo event create \"Raid em SG\" 2026-11-28 20:00 2")
                Print("     (data/hora no fuso de BRASÍLIA - BRT, UTC-3)")
                Print("  /gnomo event cancel     - cancela o evento ativo (oficial)")
                Print("  /gnomo event info       - mostra o evento ativo/último")
            elseif sub == "create" or sub == "criar" or sub == "novo" then
                if not IsGuildOfficer() then
                    Print("Só oficiais podem criar eventos.")
                    return
                end
                -- origRest sem o "create "
                local args = string.match(origRest, "^%S+%s+(.*)$") or ""
                -- Extrai nome entre aspas: "..." ou '...'
                local name, after = string.match(args, "^%s*\"(.-)\"%s*(.*)$")
                if not name then
                    name, after = string.match(args, "^%s*'(.-)'%s*(.*)$")
                end
                if not name then
                    Print("|cFFFF8080Uso:|r /gnomo event create \"Nome\" YYYY-MM-DD HH:MM <horas>")
                    return
                end
                local dstr, tstr, durStr = string.match(after, "^(%d%d%d%d%-%d%d%-%d%d)%s+(%d%d:%d%d)%s+(%S+)$")
                if not dstr then
                    Print("|cFFFF8080Uso:|r /gnomo event create \"Nome\" YYYY-MM-DD HH:MM <horas>")
                    Print("     ex: /gnomo event create \"Raid em SG\" 2026-11-28 20:00 2")
                    return
                end
                local startAt = ParseBRTDateTime(dstr .. " " .. tstr)
                local dur = tonumber(durStr)
                if not startAt then
                    Print("|cFFFF8080Data/hora inválida. Formato: YYYY-MM-DD HH:MM (hora de Brasília).|r")
                    return
                end
                if not dur or dur <= 0 then
                    Print("|cFFFF8080Duração deve ser um número positivo de horas.|r")
                    return
                end
                local id, err = CreateEvent(name, startAt, dur, playerName)
                if not id then
                    Print("|cFFFF8080" .. (err or "Erro ao criar evento") .. "|r")
                    return
                end
                BroadcastEvent(id)
            elseif sub == "cancel" or sub == "cancelar" then
                if not IsGuildOfficer() then
                    Print("Só oficiais podem cancelar eventos.")
                    return
                end
                local id = GnomeHunterDB.activeEventId or GnomeHunterDB.lastEventId
                if not id or not GnomeHunterDB.events[id] or GnomeHunterDB.events[id].finished then
                    Print("Não há evento ativo para cancelar.")
                    return
                end
                if CancelEvent(id) then
                    BroadcastEventClear(id)
                end
            elseif sub == "info" or sub == "status" then
                local id = GnomeHunterDB.activeEventId or GnomeHunterDB.lastEventId
                local e = id and GnomeHunterDB.events[id]
                if not e then
                    Print("Nenhum evento registrado ainda.")
                    return
                end
                local state
                if e.cancelled then state = "|cFFFF4040CANCELADO|r"
                elseif e.finished then state = "|cFFAAAAAAencerrado|r"
                elseif IsEventActiveNow(id) then state = "|cFF40FF40ATIVO|r"
                else state = "|cFFFFAA40aguardando início|r" end
                Print(("|cFFFFD100Evento:|r '%s' (%s)"):format(e.name, state))
                Print(("  início: %s | fim: %s"):format(FormatBRT(e.startAt), FormatBRT(e.endAt)))
                Print(("  criado por: %s"):format(e.setBy or "?"))
                local nParticipants = 0
                for _ in pairs(e.kills or {}) do nParticipants = nParticipants + 1 end
                Print(("  participantes com kills: %d"):format(nParticipants))
            else
                Print("Subcomando desconhecido. Use: /gnomo event help")
            end
        elseif cmd == "publish" or cmd == "publicar" or cmd == "share" then
            -- /gnomo publish [N] [semana|geral]  (ordem livre; padrão: 10, semanal)
            local n, view = 10, "week"
            for word in string.gmatch(rest or "", "%S+") do
                if word == "geral" or word == "all" or word == "total" then
                    view = "all"
                elseif word == "semana" or word == "semanal" or word == "week" then
                    view = "week"
                else
                    n = tonumber(word)
                    if not n or n < 1 or n ~= math.floor(n) then
                        Print(("Uso: /gnomo publish [N] [semana|geral]  (N entre 1 e %d)"):format(MAX_PUBLISH))
                        return
                    end
                end
            end
            if n > MAX_PUBLISH then
                Print(("Limitado a top %d para não floodar o /g."):format(MAX_PUBLISH))
            end
            PublishRankingToGuild(n, view)
        elseif cmd == "resetme" then
            ResetMyScore()
        elseif cmd == "resetall" then
            GnomeHunterDB.kills  = {}
            GnomeHunterDB.kcount = {}
            wipe(GnomeHunterDB.weekly.kills)
            wipe(GnomeHunterDB.weekly.kcount)
            if playerName then EnsureEntry(playerName) end
            Print("Base local zerada. Use /gnomo sync para pegar os valores da guild.")
            RefreshRankFrame()
        elseif cmd == "build" then
            local v, b, _, i = GetBuildInfo()
            Print("Client: "..tostring(v).." build "..tostring(b).." interface "..tostring(i))
        elseif cmd == "test" then
            local n, r, g, lvl
            if UnitExists("target") and UnitIsPlayer("target") then
                n = GetFullName("target")
                local _, englishRace = UnitRace("target")
                r = Readable(englishRace) or "Gnome"
                g = GetGuildInfo and Readable(GetGuildInfo("target")) or nil
                lvl = UnitLevel and Readable(UnitLevel("target")) or nil
                ScanUnit("target")
            else
                n, r, lvl = "TESTE", "Gnome", 60
            end
            -- Só simula: não grava, não sincroniza e não anuncia, senão
            -- qualquer um farmaria pontos repetindo o comando
            local pb = GnomeHunterDB.bounty
            local gb = GnomeHunterDB.guildBounty
            local pts = 0
            if r == "Gnome" then pts = pts + 1 end
            if pb and pb.name and NameMatchesBounty(n, pb.name) then pts = pts + BOUNTY_BONUS end
            if gb and gb.name and g and string.lower(g) == string.lower(gb.name) then
                pts = pts + GUILD_BONUS
            end
            if pts > 0 then
                Print(("|cFFAAAAAA[teste]|r %s (%s) valeria |cFF00FF00+%d pt|r - não registrado")
                    :format(n or "?", r or "?", pts))
            else
                Print(("|cFFAAAAAA[teste]|r %s (%s) não vale ponto"):format(n or "?", r or "?"))
            end
        elseif cmd == "status" then
            local tally = 0
            for _ in pairs(guidRace) do tally = tally + 1 end
            local g = 0
            for _ in pairs(guildSet) do g = g + 1 end
            Print("Players em cache: "..tally.." | Membros da guild conhecidos: "..g.." | Meu GUID: "..tostring(playerGUID))
            Print("Oficial? "..(IsGuildOfficer() and "sim" or "não"))
            local pb = GnomeHunterDB.bounty
            local gb = GnomeHunterDB.guildBounty
            Print("Player bounty: " .. (pb and (pb.name.." (setAt="..tostring(pb.setAt)..")") or "nenhum"))
            Print("Guild bounty: " .. (gb and ("<"..gb.name.."> (setAt="..tostring(gb.setAt)..")") or "nenhum"))
            EnsureWeek()
            Print(("Semana: id=%d | zera em %s | hora do servidor=%d"):format(
                GnomeHunterDB.weekly.weekId, FormatDuration(SecondsToWeeklyReset()), ServerNow()))
            -- Diagnóstico extra (v2.9.0+)
            local eventsCount = 0
            for _ in pairs(GnomeHunterDB.events or {}) do eventsCount = eventsCount + 1 end
            local playersCount = 0
            for _ in pairs(GnomeHunterDB.kills or {}) do playersCount = playersCount + 1 end
            Print(("DB: %d players | %d eventos | killLog: %d entradas | lastDumpTo: %d"):format(
                playersCount, eventsCount, #(GnomeHunterDB.killLog or {}),
                (function() local n=0; for _ in pairs(lastDumpTo) do n=n+1 end; return n end)()))
            Print(("Opts: announce=%s guildOnly=%s alerts=%s"):format(
                tostring(GnomeHunterDB.opts.announce),
                tostring(GnomeHunterDB.opts.guildOnly),
                tostring(GnomeHunterDB.opts.bountyAlerts)))
            Print(("Sync: skippedEntries=%d | peer cooldowns=%d"):format(
                skippedSyncEntries,
                (function() local n=0; for _ in pairs(lastDumpTo) do n=n+1 end; return n end)()))
            if GnomeHunterDB.lastKillAnnouncement then
                Print("Último anúncio: " .. GnomeHunterDB.lastKillAnnouncement:sub(1, 80))
            end
        elseif cmd == "stats" or cmd == "estatisticas" then
            -- Breakdowns analíticos do killLog LOCAL (só seus kills).
            -- Subcomandos: class, lvl, time, all (default).
            local sub = (rest == "" and "all") or rest
            local log = GnomeHunterDB.killLog or {}
            if #log == 0 then
                Print("Kill log vazio. Mate alguns gnomos primeiro!")
                return
            end
            local function sortedBuckets(t, keyFmt)
                local arr = {}
                for k, v in pairs(t) do arr[#arr+1] = { key = k, n = v } end
                table.sort(arr, function(a, b) return a.n > b.n end)
                return arr
            end
            local function printBuckets(label, buckets, topN)
                topN = topN or 10
                if #buckets == 0 then
                    Print(("|cFF888888  (nenhum dado de %s)|r"):format(label))
                    return
                end
                for i = 1, math.min(topN, #buckets) do
                    Print(("  %d. |cFFFFD100%s|r - %d kills"):format(i, buckets[i].key, buckets[i].n))
                end
            end

            if sub == "class" or sub == "classe" or sub == "all" then
                Print("|cFFFFD100=== Classes mais abatidas (top 10) ===|r")
                local byClass = {}
                local totalWithClass = 0
                for _, k in ipairs(log) do
                    if k.class then
                        byClass[k.class] = (byClass[k.class] or 0) + 1
                        totalWithClass = totalWithClass + 1
                    end
                end
                local unknown = #log - totalWithClass
                printBuckets("classe", sortedBuckets(byClass))
                if unknown > 0 then
                    Print(("|cFF888888  (%d kills sem classe registrada - versões anteriores a v2.10.0)|r"):format(unknown))
                end
            end

            if sub == "lvl" or sub == "level" or sub == "nivel" or sub == "all" then
                Print("|cFFFFD100=== Range de nivel (todos os kills) ===|r")
                local ranges = { ["1-19"] = 0, ["20-39"] = 0, ["40-49"] = 0,
                                 ["50-59"] = 0, ["60"] = 0, ["?"] = 0 }
                local order = { "1-19", "20-39", "40-49", "50-59", "60", "?" }
                for _, k in ipairs(log) do
                    local l = k.lvl
                    if type(l) ~= "number" or l <= 0 then
                        ranges["?"] = ranges["?"] + 1
                    elseif l <= 19 then ranges["1-19"] = ranges["1-19"] + 1
                    elseif l <= 39 then ranges["20-39"] = ranges["20-39"] + 1
                    elseif l <= 49 then ranges["40-49"] = ranges["40-49"] + 1
                    elseif l <= 59 then ranges["50-59"] = ranges["50-59"] + 1
                    else              ranges["60"]    = ranges["60"]    + 1 end
                end
                for _, r in ipairs(order) do
                    Print(("  |cFFFFD100%s|r - %d kills"):format(r, ranges[r]))
                end
            end

            if sub == "time" or sub == "hora" or sub == "all" then
                Print("|cFFFFD100=== Por periodo do dia (hora do servidor em BRT) ===|r")
                local periods = { manha = 0, tarde = 0, noite = 0, madrugada = 0 }
                for _, k in ipairs(log) do
                    if type(k.at) == "number" then
                        local brt = k.at + BRT_OFFSET
                        local h = math.floor((brt % 86400) / 3600)
                        if     h < 6  then periods.madrugada = periods.madrugada + 1
                        elseif h < 12 then periods.manha     = periods.manha + 1
                        elseif h < 18 then periods.tarde     = periods.tarde + 1
                        else               periods.noite     = periods.noite + 1 end
                    end
                end
                Print(("  |cFFFFD100Manha (6-12):|r    %d kills"):format(periods.manha))
                Print(("  |cFFFFD100Tarde (12-18):|r   %d kills"):format(periods.tarde))
                Print(("  |cFFFFD100Noite (18-24):|r   %d kills"):format(periods.noite))
                Print(("  |cFFFFD100Madrugada (0-6):|r %d kills"):format(periods.madrugada))
            end

            if sub == "race" or sub == "raca" or sub == "all" then
                Print("|cFFFFD100=== Racas mais abatidas (top 10) ===|r")
                local byRace = {}
                for _, k in ipairs(log) do
                    if k.race then byRace[k.race] = (byRace[k.race] or 0) + 1 end
                end
                printBuckets("raca", sortedBuckets(byRace))
            end

            if sub == "all" then
                Print(("|cFFFFD100=== Total ===|r %d kills registrados no log local"):format(#log))
            end

        elseif cmd == "diag" or cmd == "diagnose" then
            -- Subcomando "kill": simula o fluxo exato do RegisterKill com valores
            -- fake, pra reproduzir o bug de PARTY_KILL sem precisar matar alguém.
            if rest == "kill" then
                Print("|cFFFFD100=== Diag KILL: simulando RegisterKill com dados fake ===|r")
                if not IsInGuild() then
                    Print("|cFFFF4040Voce nao esta em uma guild.|r")
                    return
                end
                if not GnomeHunterDB.opts.announce then
                    Print("|cFFFF4040opts.announce esta OFF. Ligue com '/gnomo announce'.|r")
                    return
                end
                -- Replica exatamente o que RegisterKill faz: SafeChat + Broadcast(s) deferidos.
                local fakeMsg = ("[DIAG] %s abateu o gnomo TesteDiag [lvl 60] (+1 pt)"):format(playerName or "Alguém")
                GnomeHunterDB.lastKillAnnouncement = fakeMsg
                SafeChat(fakeMsg, "GUILD")
                WaitForAnnounceEcho(fakeMsg)
                if C_Timer and C_Timer.After then
                    C_Timer.After(0, function()
                        BroadcastMyScore()
                    end)
                end
                Print("|cFF888888Observe o /g. Se '[DIAG]...' aparecer, PARTY_KILL funcionaria.|r")
                Print("|cFF888888Se nao aparecer, o bug NAO e sobre volume de broadcasts.|r")
                return
            end
            -- Bateria de testes pra identificar por que o kill announce não chega
            -- no /g pra alguns players.
            Print("|cFFFFD100=== Diagnóstico do kill announce ===|r")

            -- 1) Hook detection
            local hooked = (_G.SendChatMessage ~= ORIGINAL_SendChatMessage)
            Print(("1) SendChatMessage global %s a referencia original do load"):format(
                hooked and "|cFFFF4040DIFERE|r (algum addon hookou)" or "|cFF40FF40bate|r"))

            -- 2) Lista addons carregados que podem hookar chat
            if GetNumAddOns and GetAddOnInfo then
                local suspects = {}
                for i = 1, GetNumAddOns() do
                    local name, _, _, loadable, reason = GetAddOnInfo(i)
                    local loaded = IsAddOnLoaded and IsAddOnLoaded(i)
                    if loaded and name then
                        local ln = string.lower(name)
                        if string.find(ln, "chat") or string.find(ln, "spam") or
                           string.find(ln, "filter") or string.find(ln, "prat") then
                            suspects[#suspects + 1] = name
                        end
                    end
                end
                if #suspects > 0 then
                    Print("2) Addons suspeitos carregados: " .. table.concat(suspects, ", "))
                else
                    Print("2) Nenhum addon obvio de chat/spam/filter carregado")
                end
            end

            -- 3) Combat state
            local inCombat = InCombatLockdown and InCombatLockdown() or false
            Print(("3) Combate agora: %s"):format(inCombat and "SIM" or "nao"))

            -- 4) Guild info
            Print(("4) IsInGuild: %s | opts.announce: %s"):format(
                tostring(IsInGuild()), tostring(GnomeHunterDB.opts.announce)))

            -- 5) Falhas registradas
            local failures = GnomeHunterDB.announceFailures or {}
            Print(("5) Falhas registradas (ultimas %d de %d max):"):format(
                #failures, ANNOUNCE_FAILURES_MAX))
            local showN = math.min(5, #failures)
            for i = #failures - showN + 1, #failures do
                local f = failures[i]
                if f then
                    Print(("   [%s%s]: %s"):format(
                        date("%d/%m %H:%M", f.at + BRT_OFFSET),
                        f.sendChatHooked and " HOOKED" or "",
                        (f.msg or ""):sub(1, 60)))
                end
            end

            -- 6) Testes ativos — dispara 3 sends com rótulos diferentes pra ver quais passam
            Print("|cFFFFD1006) Enviando 3 testes no /g (observe se aparecem):|r")
            Print("   A) direto via original SendChatMessage")
            Print("   B) via SafeChat (o addon usa este)")
            Print("   C) via pcall direto")
            if ORIGINAL_SendChatMessage then
                pcall(ORIGINAL_SendChatMessage, "[GH diag A] direto via original", "GUILD")
            end
            SafeChat("[GH diag B] via SafeChat", "GUILD")
            pcall(SendChatMessage, "[GH diag C] via pcall direto", "GUILD")
            Print("|cFF888888Verifique o /g agora. Se A ou C aparecem mas B nao, SafeChat tem problema.|r")
            Print("|cFF888888Se B aparece mas kills reais nao, problema e especifico do RegisterKill.|r")

        elseif cmd == "migrate" then
            ScheduleRosterRefresh()
            local before = 0
            for _ in pairs(GnomeHunterDB.kills) do before = before + 1 end
            MigrateKillsToFullNames()
            local after = 0
            for _ in pairs(GnomeHunterDB.kills) do after = after + 1 end
            Print(("Migração: %d entries antes -> %d depois (%d duplicatas mescladas)"):format(
                before, after, before - after))
            RefreshRankFrame()
        elseif cmd == "me" then
            Print("=== Debug: nome capturado ===")
            Print("playerName (addon): '" .. tostring(playerName) .. "'")
            Print("UnitName('player'): '" .. tostring(UnitName("player")) .. "'")
            if GetUnitName then
                Print("GetUnitName false: '" .. tostring(GetUnitName("player", false)) .. "'")
                Print("GetUnitName true:  '" .. tostring(GetUnitName("player", true)) .. "'")
            end
            if UnitFullName then
                local n, r = UnitFullName("player")
                Print(("UnitFullName: name='%s' realm='%s'"):format(tostring(n), tostring(r)))
            end
            Print("playerKey (normalizado): '" .. tostring(playerKey) .. "'")
            Print("Realm: '" .. tostring(GetRealmName and GetRealmName() or "?") .. "'")
        elseif cmd == "roster" then
            ScheduleRosterRefresh()
            RefreshGuildRoster()
            Print("=== Guild roster conhecido ===")
            Print("Meu nome: "..tostring(playerName).." | normalizado: "..tostring(playerKey))
            local count = 0
            for key, orig in pairs(guildSet) do
                local rank = guildRanks[key]
                local marker = (rank and rank <= 1) and " |cFFFFD100[OFICIAL]|r" or ""
                Print(("  %s (key=%s, rank=%s)%s"):format(orig, key, tostring(rank), marker))
                count = count + 1
                if count >= 30 then Print("  ... (truncado)"); break end
            end
            if count == 0 then Print("  (vazio - guild roster não carregado ou guild offline)") end
        elseif cmd == "help" or cmd == "?" then
            Print("Comandos:")
            Print("  /gnomo                  - ranking SEMANAL no chat (zera terça 12:00)")
            Print("  /gnomo geral            - ranking GERAL no chat")
            Print("  /gnomo ui               - abre/fecha janela")
            Print("  /gnomo sync             - pede valores da guild")
            Print("  /gnomo guildonly        - alterna filtro 'só membros da guild'")
            Print("  /gnomo alerts           - liga/desliga alerta de bounty próximo")
            Print("  /gnomo announce         - liga/desliga anúncio automático de kills na guild")
            Print("  /gnomo deathannounce    - liga/desliga anúncio de MORTE em open-world PvP (default OFF)")
            Print("  /gnomo autoedit         - se o announce nao chegar em 3s, auto-abre o chat (default OFF)")
            Print("  /gnomo diag             - diagnóstico do kill announce (3 testes isolados + log)")
            Print("  /gnomo stats [class|lvl|time|race|all] - estatisticas analiticas do seu kill log")
            Print("  /gnomo minimap          - mostra/oculta botão no minimap")
            Print("  /gnomo testalert        - dispara um alerta de teste")
            Print("  /gnomo bounty <nome completo> [raça entre colchetes]  - define player bounty (oficial)")
            Print("     ex: /gnomo bounty Bollha Tall      ou      /gnomo bounty Bollha Tall [Human]")
            Print("  /gnomo bounty clear     - remove player bounty (oficial)")
            Print("  /gnomo guildbounty <nome da guild>  - define guild bounty (oficial)")
            Print("  /gnomo guildbounty clear  - remove guild bounty (oficial)")
            Print("  /gnomo event create \"Nome\" YYYY-MM-DD HH:MM <horas> - cria evento em horário BRT (oficial)")
            Print("  /gnomo event cancel     - cancela evento ativo (oficial)")
            Print("  /gnomo event info       - mostra status do evento atual")
            Print("  /gnomo publish [N] [geral] - envia top N (padrão 10, semanal) no chat da guild")
            Print("  /gnomo post             - reenvia o ultimo anuncio de kill (se o direto caiu)")
            Print("  /gnomo resetme          - zera sua contagem")
            Print("  /gnomo resetall         - zera base local")
            Print("  /gnomo test             - simula kill no target (não conta ponto)")
            Print("  /gnomo status           - debug")
            Print("  /gnomo build            - versão do cliente")
        else
            Print("Comando desconhecido. /gnomo help")
        end
    end

    -- =================================================================
    -- Identificação do killer (sem combat log no Forever)
    -- Considera o target e todas as nameplates visíveis. Só retorna um unit
    -- se houver EXATAMENTE UM player hostil vivo mirando em você e nenhum
    -- NPC hostil mirando em você (senão a morte provavelmente foi PvE ou
    -- é ambígua - melhor não anunciar do que culpar a pessoa errada).
    -- =================================================================
    local function FindLikelyKiller()
        local seen = {}          -- GUID -> true (target e nameplate podem ser o mesmo)
        local playerUnit, playerCount = nil, 0
        local npcOnMe = false

        local function consider(unit)
            if not Readable(UnitExists(unit)) then return end
            local guid = Readable(UnitGUID(unit))
            if type(guid) ~= "string" or seen[guid] then return end
            seen[guid] = true
            if not Readable(UnitCanAttack("player", unit)) then return end
            if Readable(UnitIsDead(unit)) then return end
            if not Readable(UnitIsUnit(unit .. "target", "player")) then return end
            if Readable(UnitIsPlayer(unit)) then
                playerCount = playerCount + 1
                playerUnit = unit
            else
                npcOnMe = true
            end
        end

        consider("target")
        for i = 1, 40 do
            consider("nameplate" .. i)
        end

        if npcOnMe or playerCount ~= 1 then return nil end
        return playerUnit
    end

    -- =================================================================
    -- Handler principal
    -- =================================================================
    local function MainHandler(frame, event, arg1, arg2, arg3, arg4)
        if event == "PLAYER_LOGIN" then
            playerName = GetFullName("player")   -- nome completo incluindo sobrenome
            playerGUID = UnitGUID("player")
            playerKey  = NormKey(playerName)

            -- GC: remove eventos órfãos (sem referência) do DB. Rodada única no login.
            local gcRemoved = GCOrphanEvents()
            if gcRemoved > 0 then
                Print(("|cFF888888GC: %d evento(s) orfao(s) removido(s) do DB.|r"):format(gcRemoved))
            end

            -- Migração: se o DB tem a versão truncada (só primeiro nome) do mesmo player,
            -- move os scores para o nome completo e remove a entry antiga.
            if playerName and string.find(playerName, " ") then
                local firstOnly = string.match(playerName, "^(%S+)")
                if firstOnly and firstOnly ~= playerName then
                    for _, view in ipairs(SCORE_STORES) do
                        local s = ScoreStore(view)
                        if s.kills[firstOnly] then
                            s.kills[playerName]  = (s.kills[playerName]  or 0) + (s.kills[firstOnly]  or 0)
                            s.kcount[playerName] = (s.kcount[playerName] or 0) + (s.kcount[firstOnly] or 0)
                            s.kills[firstOnly]  = nil
                            s.kcount[firstOnly] = nil
                            if view == "all" then
                                Print(("Migração: '%s' -> '%s'"):format(firstOnly, playerName))
                            end
                        end
                    end
                end
            end

            -- Semana pode ter virado enquanto estava offline
            EnsureWeek()
            EnsureEntry(playerName)

            -- Checa a virada da semana + estado de evento a cada 30s
            if C_Timer and C_Timer.NewTicker then
                C_Timer.NewTicker(30, function()
                    if EnsureWeek() then
                        EnsureEntry(playerName)
                        Print("|cFFFFD100Novo ranking semanal começou!|r Boa caçada.")
                    end
                    TickEvents()        -- detecta start/end automático de eventos
                    RefreshRankFrame()  -- atualiza contagem regressiva (no-op se fechado)
                end)
            end
            ScheduleRosterRefresh()
            if C_Timer and C_Timer.After then
                -- Primeira passada em 3s: anuncia meu score e pede os outros
                C_Timer.After(3, function()
                    if IsInGuild() then
                        BroadcastMyScore()                 -- todos sabem meu score
                        StartFullSync()                    -- peço os deles + ranking completo
                        Broadcast("BOUNTYREQ:")
                        Broadcast("GBREQ:")
                        Broadcast("EVENTREQ:")
                    end
                end)
                -- Segunda passada em 15s: re-tenta caso alguém tenha falhado o whisper
                C_Timer.After(15, function()
                    if IsInGuild() then
                        Broadcast("REQ:" .. playerName)
                    end
                end)
            end

        elseif event == "PLAYER_TARGET_CHANGED" then
            ScanUnit("target")

        elseif event == "UPDATE_MOUSEOVER_UNIT" then
            ScanUnit("mouseover")

        elseif event == "NAME_PLATE_UNIT_ADDED" then
            ScanUnit(arg1)

        elseif event == "GUILD_ROSTER_UPDATE" then
            RefreshGuildRoster()
            RefreshRankFrame()

        elseif event == "PLAYER_DEAD" then
            -- Opt-in: desligado por padrão. Toggle via /gnomo deathannounce
            if not GnomeHunterDB.opts.announceDeath then return end
            if not IsInGuild() then return end
            -- Ignora mortes em instâncias (dungeon/raid/BG/arena) - só open-world PvP
            if IsInInstance then
                local inst = IsInInstance()
                if inst then return end
            end
            -- Precisa identificar o killer com segurança, caso contrário
            -- não anuncia (evita PvE, fall damage, DoT residual, alvo errado)
            local killerUnit = FindLikelyKiller()
            if not killerUnit then return end
            local killer = GetFullName(killerUnit)
            if not killer then return end
            local killerLvl
            if UnitLevel then
                local lvl = Readable(UnitLevel(killerUnit))
                if type(lvl) == "number" and lvl > 0 then killerLvl = lvl end
            end
            local _, englishRace = UnitRace(killerUnit)
            local killerRace = Readable(englishRace)
            local me = playerName or "Alguém"
            local lvlTag = killerLvl and (" [lvl %d]"):format(killerLvl) or ""
            local msg
            if killerRace == "Gnome" then
                msg = ("%s foi morto pelo gnomo %s%s"):format(me, killer, lvlTag)
            else
                msg = ("%s foi morto por %s%s"):format(me, killer, lvlTag)
            end
            SafeChat(msg, "GUILD")

        elseif event == "PARTY_KILL" then
            local attackerGUID = Readable(arg1)
            local targetGUID   = Readable(arg2)
            if not attackerGUID or not targetGUID then return end
            if attackerGUID ~= playerGUID then return end
            local race  = guidRace[targetGUID]
            local name  = guidName[targetGUID]
            local gname = guidGuild[targetGUID]
            local lvl   = guidLevel[targetGUID]
            local class = guidClass[targetGUID]

            local pb = GnomeHunterDB.bounty
            local gb = GnomeHunterDB.guildBounty
            local isPlayerBounty = pb and pb.name and name
                and NameMatchesBounty(name, pb.name)
            local isGuildBounty = gb and gb.name and gname
                and string.lower(gname) == string.lower(gb.name)

            if race == "Gnome" or isPlayerBounty or isGuildBounty then
                RegisterKill(name or "um inimigo", race, gname, lvl, class)
                RefreshRankFrame()
                guidRace[targetGUID]  = nil
                guidName[targetGUID]  = nil
                guidGuild[targetGUID] = nil
                guidLevel[targetGUID] = nil
                guidClass[targetGUID] = nil
            end

        elseif event == "CHAT_MSG_GUILD" then
            -- Detector de echo do próprio anúncio. arg1 = texto da msg, arg2 = autor
            -- com realm ("Nome-Realm" ou só "Nome"). Extraímos só o nome.
            -- Em BG, arg2 pode ser um secret string value (tainting proteção) - envolve
            -- com Readable() pra não disparar erro Lua ao chamar string.match.
            local msgText = Readable(arg1)
            local authorFull = Readable(arg2) or ""
            if type(msgText) ~= "string" or type(authorFull) ~= "string" then return end
            local authorName = string.match(authorFull, "^([^-]+)") or authorFull
            if msgText ~= "" and authorName ~= "" then
                NoteGuildChatEcho(msgText, authorName)
            end

        elseif event == "CHAT_MSG_ADDON" then
            -- Em BG, prefix/message/sender podem ser secret string values. Envolve
            -- com Readable() pra evitar erro Lua em string.match/find subsequente.
            local prefix  = Readable(arg1)
            local message = Readable(arg2)
            local channel = Readable(arg3)
            local sender  = Readable(arg4)
            if prefix ~= ADDON_PREFIX or type(sender) ~= "string" or sender == "" then return end
            if type(message) ~= "string" then return end
            local senderName = string.match(sender, "^([^-]+)") or sender
            if senderName == playerName then return end
            local cmd = string.match(message, "^([^:]+):")

            if cmd == "SCORE" then
                -- v2.4.3+: SCORE:name:pts:kcount
                local _, _, who, pts, kc = string.find(message, "^SCORE:([^:]+):(%d+):(%d+)$")
                if not who then
                    -- v2.4.x: SCORE:name:pts
                    _, _, who, pts = string.find(message, "^SCORE:([^:]+):(%d+)$")
                    kc = pts   -- fallback: assume 1pt por kill
                end
                if who and pts then
                    -- Se o sender mandou só o primeiro nome (addon antigo), promove
                    -- para nome completo usando o guild roster
                    who = ResolveScoreName(who)
                    -- MAX: um score menor vindo do dono é resto de DB perdido/antigo.
                    -- Reset legítimo (resetme) chega antes via SYNC com época nova.
                    MergeScore(GnomeHunterDB, who, tonumber(pts), tonumber(kc))
                    RefreshRankFrame()
                end

            elseif cmd == "WSCORE" then
                -- v2.5.0+: WSCORE:name:weekId:pts:kcount
                local _, _, who, wk, pts, kc = string.find(message, "^WSCORE:([^:]+):(%-?%d+):(%d+):(%d+)$")
                if who then
                    EnsureWeek()
                    local w = GnomeHunterDB.weekly
                    -- Só aceita score da semana ATUAL (score de semana passada
                    -- de quem ficou offline na virada é descartado)
                    if tonumber(wk) == w.weekId then
                        who = ResolveScoreName(who)
                        MergeScore(w, who, tonumber(pts), tonumber(kc))
                        RefreshRankFrame()
                    end
                end

            elseif cmd == "REQ" then
                -- Whisper direto pra quem pediu, não polui a guild com N respostas
                SendMyScore(sender)
                -- Me candidato a mandar o ranking completo (só clientes v2.7+ entendem)
                Whisper("SYNCOK:" .. KnownPlayersCount(), sender)

            elseif cmd == "SYNCOK" then
                -- Só vale durante a janela de coleta do StartFullSync
                if not syncCandidates then return end
                local n = tonumber(string.match(message, "^SYNCOK:(%d+)$"))
                if not n or n == 0 then return end
                syncCandidates[sender] = { n = n, officer = IsRosterOfficer(senderName) }

            elseif cmd == "SYNCREQ" then
                SendFullRanking(sender)

            elseif cmd == "SYNC" then
                -- SYNC:view:weekId:resetAt:nome,pts,kc,ep;...
                local _, _, view, wk, rat, body =
                    string.find(message, "^SYNC:(%a+):(%-?%d+):(%d+):(.*)$")
                if view ~= "all" and view ~= "week" then return end
                rat = tonumber(rat)
                local myResetAt = GnomeHunterDB.resetAt or 0
                if rat < myResetAt then return end  -- ranking de antes do último RESETALL
                if rat > myResetAt then
                    -- Perdi um RESETALL (estava offline). Só aceito de oficial,
                    -- igual ao próprio RESETALL.
                    if not IsRosterOfficer(senderName) then return end
                    -- RESETALL grava time() (relógio local do oficial): tolera 1 dia de desvio
                    if rat > ServerNow() + 86400 then return end
                    GnomeHunterDB.kills  = {}
                    GnomeHunterDB.kcount = {}
                    wipe(GnomeHunterDB.weekly.kills)
                    wipe(GnomeHunterDB.weekly.kcount)
                    if playerName then EnsureEntry(playerName) end
                    GnomeHunterDB.resetAt = rat
                    Print(("|cFFFFD100Ranking foi zerado por um oficial enquanto você estava offline (via %s).|r")
                        :format(senderName or "?"))
                end
                if view == "week" then
                    EnsureWeek()
                    if tonumber(wk) ~= GnomeHunterDB.weekly.weekId then return end
                end
                for who, pts, kc, ep in string.gmatch(body, "([^,;]+),(%d+),(%d+),(%d+)") do
                    MergeSyncEntry(view, ResolveScoreName(who), tonumber(pts), tonumber(kc), tonumber(ep))
                end
                RefreshRankFrame()

            -- PLAYER BOUNTY - só aceita de oficial
            elseif cmd == "BOUNTY" then
                if not IsRosterOfficer(senderName) then return end
                -- formato v2.4: BOUNTY:name:race:setBy:setAt
                -- formato v2.3: BOUNTY:name:race:setBy  (sem setAt, tratamos como 0)
                local _, _, bname, brace, bby, bat = string.find(message, "^BOUNTY:([^:]+):([^:]+):([^:]+):(%d+)$")
                if not bname then
                    _, _, bname, brace, bby = string.find(message, "^BOUNTY:([^:]+):([^:]+):(.+)$")
                    bat = "0"
                end
                if bname then
                    local newAt = tonumber(bat) or 0
                    local cur = GnomeHunterDB.bounty
                    local curAt = (cur and cur.setAt) or 0
                    -- só atualiza se o update é mais novo (ou não temos nada)
                    if newAt >= curAt then
                        -- só anuncia se é REALMENTE um bounty diferente
                        local reallyNew = (not cur) or cur.name ~= bname or newAt > curAt
                        GnomeHunterDB.bounty = { name = bname, race = brace, setBy = bby, setAt = newAt }
                        wipe(lastAlertAt)
                        if reallyNew then
                            Print(("|cFFFFD100Novo bounty da guild:|r %s (%s) por %s"):format(bname, brace or "?", bby or "?"))
                        end
                        RefreshRankFrame()
                    end
                end

            elseif cmd == "BOUNTYCLR" then
                if not IsRosterOfficer(senderName) then return end
                -- formato v2.4: BOUNTYCLR:clearedAt
                -- formato v2.3: BOUNTYCLR:  (sem timestamp -> ignora para evitar wipe fantasma)
                local _, _, clrAt = string.find(message, "^BOUNTYCLR:(%d+)$")
                clrAt = tonumber(clrAt)
                if clrAt then
                    local curAt = (GnomeHunterDB.bounty and GnomeHunterDB.bounty.setAt) or 0
                    if clrAt > curAt then
                        GnomeHunterDB.bounty = nil
                        GnomeHunterDB.bountyClearedAt = clrAt
                        wipe(lastAlertAt)
                        Print("|cFFFFD100Bounty de player removido.|r")
                        RefreshRankFrame()
                    end
                end
                -- Sem timestamp: ignorado (consertar bug do bounty sumindo)

            elseif cmd == "BOUNTYREQ" then
                -- SÓ responde se oficial E tem bounty ativo - e via WHISPER pra não spammar
                if IsGuildOfficer() and GnomeHunterDB.bounty then
                    SendBounty(sender)
                end

            -- GUILD BOUNTY - só aceita de oficial
            elseif cmd == "GBNTY" then
                if not IsRosterOfficer(senderName) then return end
                local _, _, gbname, gbby, gbat = string.find(message, "^GBNTY:([^:]+):([^:]+):(%d+)$")
                if gbname then
                    local newAt = tonumber(gbat) or 0
                    local cur = GnomeHunterDB.guildBounty
                    local curAt = (cur and cur.setAt) or 0
                    if newAt >= curAt then
                        local reallyNew = (not cur) or cur.name ~= gbname or newAt > curAt
                        GnomeHunterDB.guildBounty = { name = gbname, setBy = gbby, setAt = newAt }
                        wipe(lastAlertAt)
                        if reallyNew then
                            Print(("|cFFFFD100Novo guild bounty:|r <%s> por %s"):format(gbname, gbby or "?"))
                        end
                        RefreshRankFrame()
                    end
                end

            elseif cmd == "GBCLR" then
                if not IsRosterOfficer(senderName) then return end
                local _, _, clrAt = string.find(message, "^GBCLR:(%d+)$")
                clrAt = tonumber(clrAt)
                if clrAt then
                    local curAt = (GnomeHunterDB.guildBounty and GnomeHunterDB.guildBounty.setAt) or 0
                    if clrAt > curAt then
                        GnomeHunterDB.guildBounty = nil
                        GnomeHunterDB.guildBountyClearedAt = clrAt
                        wipe(lastAlertAt)
                        Print("|cFFFFD100Guild bounty removido.|r")
                        RefreshRankFrame()
                    end
                end

            elseif cmd == "GBREQ" then
                if IsGuildOfficer() and GnomeHunterDB.guildBounty then
                    SendGuildBounty(sender)
                end

            -- EVENTOS - só oficiais podem anunciar/cancelar
            elseif cmd == "EVENT" then
                if not IsRosterOfficer(senderName) then return end
                -- EVENT:id:startAt:endAt:setBy:setAt:name
                local _, _, eid, sAt, eAt, sBy, sTime, ename =
                    string.find(message, "^EVENT:([^:]+):(%d+):(%d+):([^:]+):(%d+):(.+)$")
                if not eid then return end
                sAt, eAt, sTime = tonumber(sAt), tonumber(eAt), tonumber(sTime)
                if not (sAt and eAt and sTime) or eAt <= sAt then return end
                local existing = GnomeHunterDB.events[eid]
                -- Rejeita se já cancelamos este eventId com timestamp mais novo
                local cancelAt = GnomeHunterDB.eventCancelsAt[eid]
                if cancelAt and cancelAt >= sTime then return end
                -- Só aceita update se é mais novo
                if existing and existing.setAt and existing.setAt > sTime then return end
                GnomeHunterDB.events[eid] = {
                    id       = eid,
                    name     = ename,
                    startAt  = sAt,
                    endAt    = eAt,
                    setBy    = sBy,
                    setAt    = sTime,
                    kills    = (existing and existing.kills)  or {},
                    kcount   = (existing and existing.kcount) or {},
                    finished = false,
                    cancelled = false,
                    announcedStart = existing and existing.announcedStart or false,
                    announcedEnd   = existing and existing.announcedEnd   or false,
                }
                if not existing then
                    table.insert(GnomeHunterDB.eventHistoryIds, eid)
                    PruneEventHistory()
                    Print(("|cFFFFD100Novo evento da guild:|r '%s' (ate %s) por %s"):format(
                        ename, FormatBRT(eAt), sBy or "?"))
                end
                TickEvents()
                RefreshRankFrame()

            elseif cmd == "EVENTCLR" then
                if not IsRosterOfficer(senderName) then return end
                local _, _, eid, clrAt = string.find(message, "^EVENTCLR:([^:]+):(%d+)$")
                clrAt = tonumber(clrAt)
                if not (eid and clrAt) then return end
                local e = GnomeHunterDB.events[eid]
                if e and e.setAt and e.setAt > clrAt then return end
                GnomeHunterDB.eventCancelsAt[eid] = math.max(
                    GnomeHunterDB.eventCancelsAt[eid] or 0, clrAt)
                if e then
                    e.cancelled = true
                    if GnomeHunterDB.activeEventId == eid then
                        GnomeHunterDB.activeEventId = nil
                    end
                    Print(("|cFFFFD100Evento '%s' cancelado por oficial.|r"):format(e.name or eid))
                    RefreshRankFrame()
                end

            elseif cmd == "EVENTREQ" then
                -- Oficiais respondem com o evento ativo atual (via whisper)
                if IsGuildOfficer() and GnomeHunterDB.activeEventId then
                    SendEvent(sender, GnomeHunterDB.activeEventId)
                end
                -- Todos (não só oficiais) também respondem com seu ESCORE do evento ativo
                if GnomeHunterDB.activeEventId then
                    SendEventScore(sender, GnomeHunterDB.activeEventId)
                end

            elseif cmd == "ESCORE" then
                -- ESCORE:eventId:player:pts:kcount
                local _, _, eid, who, pts, kc =
                    string.find(message, "^ESCORE:([^:]+):([^:]+):(%d+):(%d+)$")
                if not eid then return end
                local e = GnomeHunterDB.events[eid]
                if not e or e.cancelled then return end
                -- Normalize nome via roster
                local full = FindFullNameInRoster(who)
                if full and full ~= who then
                    if e.kills[who]  then e.kills[who]  = nil end
                    if e.kcount[who] then e.kcount[who] = nil end
                    who = full
                end
                -- Mesma política de MAX usada no SCORE/WSCORE
                e.kills[who]  = math.max(e.kills[who]  or 0, tonumber(pts) or 0)
                e.kcount[who] = math.max(e.kcount[who] or 0, tonumber(kc)  or 0)
                RefreshRankFrame()

            -- Reset global - só aceita de oficial e com timestamp mais novo que o último reset
            elseif cmd == "RESETALL" then
                if not IsRosterOfficer(senderName) then return end
                local _, _, at = string.find(message, "^RESETALL:(%d+)$")
                at = tonumber(at)
                if not at then return end
                if at <= (GnomeHunterDB.resetAt or 0) then return end
                GnomeHunterDB.kills  = {}
                GnomeHunterDB.kcount = {}
                wipe(GnomeHunterDB.weekly.kills)
                wipe(GnomeHunterDB.weekly.kcount)
                if playerName then EnsureEntry(playerName) end
                GnomeHunterDB.resetAt = at
                Print(("|cFFFFD100Ranking zerado pelo oficial %s.|r"):format(senderName or "?"))
                RefreshRankFrame()
            end
        end
    end

    -- =================================================================
    -- Setup final
    -- =================================================================
    if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then
        pcall(C_ChatInfo.RegisterAddonMessagePrefix, ADDON_PREFIX)
    end

    _G.SLASH_GNOMEHUNTER1 = "/gnomo"
    _G.SLASH_GNOMEHUNTER2 = "/gnome"
    _G.SLASH_GNOMEHUNTER3 = "/gnomehunter"
    SlashCmdList["GNOMEHUNTER"] = SlashHandler

    -- Wrapper pcall ao redor do MainHandler como ultima linha de defesa
    -- contra erros Lua causados por secret values ou outros edge cases em BG.
    -- Loga a falha no chat local (throttled) em vez de propagar pro WoW.
    local lastMainHandlerErrorAt = -math.huge
    self:SetScript("OnEvent", function(frame, event, a1, a2, a3, a4)
        local ok, err = pcall(MainHandler, frame, event, a1, a2, a3, a4)
        if not ok then
            local now = GetTime and GetTime() or 0
            if now - lastMainHandlerErrorAt >= 30 then
                lastMainHandlerErrorAt = now
                Print(("|cFFFF4040MainHandler erro em %s:|r %s"):format(event, tostring(err)))
            end
        end
    end)

    local function SafeReg(evt)
        local ok = pcall(self.RegisterEvent, self, evt)
        if not ok then Print("Evento não registrado: " .. evt) end
    end

    SafeReg("PLAYER_LOGIN")
    SafeReg("PLAYER_TARGET_CHANGED")
    SafeReg("UPDATE_MOUSEOVER_UNIT")
    SafeReg("NAME_PLATE_UNIT_ADDED")
    SafeReg("PARTY_KILL")
    SafeReg("PLAYER_DEAD")
    SafeReg("GUILD_ROSTER_UPDATE")
    SafeReg("CHAT_MSG_ADDON")
    SafeReg("CHAT_MSG_GUILD")

    BuildMinimapButton()

    Print("Carregado (v" .. VERSION .. "). /gnomo ui para abrir a janela.")
end)
