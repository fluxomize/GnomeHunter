-- Mocks mínimos da API do WoW/Blizzard pra rodar testes em Lua standalone.
-- Cada teste pode sobrescrever campos pra controlar o cenário (ex: osOffset).

local M = {}

-- ============================================================
-- Relógios (time / date / GetServerTime)
--
-- osOffset = deslocamento (segundos) do SO em relação ao UTC.
--   -10800 = SO em Brasília (BRT = UTC-3)
--        0 = SO em UTC
-- fakeNowUtc = epoch UTC "atual" que os mocks retornam.
-- ============================================================
M.osOffset   = -10800
M.fakeNowUtc = 1717200000  -- 2024-06-01 00:00 UTC (arbitrário)

-- Devolve uma tabela com os componentes UTC de um epoch (equivalente a date("!*t", epoch))
local function utcTable(epoch)
    local secs = epoch % 86400
    local days = math.floor(epoch / 86400)
    local hour = math.floor(secs / 3600)
    local min  = math.floor((secs % 3600) / 60)
    local sec  = secs % 60

    -- Cálculo de ano/mês/dia a partir dos dias desde 1970-01-01.
    -- Implementação simples e correta (algoritmo de Howard Hinnant).
    local function fdiv(a, b) return math.floor(a / b) end
    local z = days + 719468
    local era = fdiv((z >= 0 and z or z - 146096), 146097)
    local doe = z - era * 146097
    local yoe = fdiv(doe - fdiv(doe, 1460) + fdiv(doe, 36524) - fdiv(doe, 146096), 365)
    local y   = yoe + era * 400
    local doy = doe - (365*yoe + fdiv(yoe, 4) - fdiv(yoe, 100))
    local mp  = fdiv(5*doy + 2, 153)
    local d   = doy - fdiv(153*mp + 2, 5) + 1
    local m   = mp + (mp < 10 and 3 or -9)
    if m <= 2 then y = y + 1 end

    return { year = y, month = m, day = d, hour = hour, min = min, sec = sec, wday = 1, yday = 1, isdst = false }
end

-- Converte uma tabela {year, month, day, hour, min, sec} interpretada como UTC em epoch
local function utcTableToEpochTrue(t)
    -- Algoritmo inverso de utcTable: days since 1970-01-01
    local function fdiv(a, b) return math.floor(a / b) end
    local y, m, d = t.year, t.month, t.day
    if m <= 2 then y = y - 1 end
    local era = fdiv((y >= 0 and y or y - 399), 400)
    local yoe = y - era * 400
    local doy = fdiv(153 * (m + (m > 2 and -3 or 9)) + 2, 5) + d - 1
    local doe = yoe * 365 + fdiv(yoe, 4) - fdiv(yoe, 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + (t.hour or 0) * 3600 + (t.min or 0) * 60 + (t.sec or 0)
end

-- `time(nil)` → epoch UTC atual. `time(table)` → interpreta table como LOCAL do SO.
M.time = function(t)
    if t == nil then return M.fakeNowUtc end
    -- interpreta como LOCAL do SO: converte pra UTC usando osOffset
    -- Se SO=BRT (-10800), "17h LOCAL" = 17h BRT = 20h UTC → UTC = LOCAL - (-10800) = LOCAL + 10800
    -- Em geral: UTC = valor_como_se_fosse_UTC - osOffset
    return utcTableToEpochTrue(t) - M.osOffset
end

-- `date("!*t", epoch)` → tabela UTC. `date("*t", epoch)` → tabela LOCAL. `date("!*t")` → agora UTC.
M.date = function(fmt, epoch)
    epoch = epoch or M.fakeNowUtc
    if fmt == "!*t" then
        return utcTable(epoch)
    elseif fmt == "*t" then
        -- LOCAL = UTC + osOffset
        return utcTable(epoch + M.osOffset)
    else
        error("mock date: formato não suportado: " .. tostring(fmt))
    end
end

-- GetServerTime: sempre UTC
M.GetServerTime = function() return M.fakeNowUtc end

-- ============================================================
-- Chat
-- ============================================================
M.sentChatMessages = {}   -- array { { msg, channel }, ... }
M.sendChatShouldError = false  -- true pra forçar SendChatMessage a erro

M.SendChatMessage = function(msg, channel)
    if M.sendChatShouldError then
        error("SendChatMessage(): simulated failure")
    end
    table.insert(M.sentChatMessages, { msg = msg, channel = channel })
end

-- Print coletado pelos testes
M.printedLines = {}
M.DEFAULT_CHAT_FRAME = {
    AddMessage = function(self, line) table.insert(M.printedLines, line) end
}

-- ============================================================
-- GetTime: relógio interno do cliente (segundos desde login)
-- ============================================================
M.fakeGameTime = 0
M.GetTime = function() return M.fakeGameTime end

-- ============================================================
-- Helpers de teste
-- ============================================================
function M.reset()
    M.osOffset = -10800
    M.fakeNowUtc = 1717200000
    M.fakeGameTime = 0
    M.sentChatMessages = {}
    M.printedLines = {}
    M.sendChatShouldError = false
end

-- Instala os mocks como globals (equivalente ao env do WoW)
function M.install()
    _G.time             = M.time
    _G.date             = M.date
    _G.GetServerTime    = M.GetServerTime
    _G.GetTime          = M.GetTime
    _G.SendChatMessage  = M.SendChatMessage
    _G.DEFAULT_CHAT_FRAME = M.DEFAULT_CHAT_FRAME
end

return M
