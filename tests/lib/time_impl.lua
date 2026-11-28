-- ============================================================================
-- Funções de conversão UTC <-> BRT do GnomeHunter.
--
-- MANTER EM SYNC COM GnomeHunter.lua (seção "Eventos / ParseBRTDateTime").
-- Esta é uma cópia pra fins de teste. Se mudar aqui, mude lá também. O CI
-- em .github/workflows/tests.yml roda os testes em cada push/PR.
--
-- As funções abaixo são AUTO-CONTIDAS: dependem só de time/date do Lua +
-- GetServerTime da API do WoW. Não têm side effects.
-- ============================================================================

local M = {}

M.BRT_OFFSET = -3 * 3600   -- Brasília = UTC-3, sem horário de verão

-- Devolve epoch UTC equivalente a "agora" (fallback pra time() se GetServerTime
-- não estiver disponível). NÃO usa relógio local do SO.
function M.ServerNow()
    if GetServerTime then
        local ok, t = pcall(GetServerTime)
        if ok and type(t) == "number" and t > 0 then return t end
    end
    return time()
end

-- time(table) do Lua interpreta a tabela como LOCAL (do SO) e devolve epoch UTC.
-- Essa helper interpreta a tabela como UTC devolvendo epoch UTC, independente do SO.
function M.UtcTableToEpoch(t)
    local offsetSO = time() - time(date("!*t"))
    return time(t) + offsetSO
end

-- Converte "YYYY-MM-DD HH:MM" (BRT) para unix epoch UTC. nil se inválido.
function M.ParseBRTDateTime(str)
    if type(str) ~= "string" then return nil end
    local Y, M_, D, h, m = string.match(str, "^(%d%d%d%d)%-(%d%d)%-(%d%d)%s+(%d%d):(%d%d)$")
    if not Y then return nil end
    Y, M_, D, h, m = tonumber(Y), tonumber(M_), tonumber(D), tonumber(h), tonumber(m)
    if not (Y and M_ and D and h and m) then return nil end
    if M_ < 1 or M_ > 12 or D < 1 or D > 31 or h < 0 or h > 23 or m < 0 or m > 59 then
        return nil
    end
    local epochIfUtc = M.UtcTableToEpoch({ year = Y, month = M_, day = D, hour = h, min = m, sec = 0 })
    return epochIfUtc - M.BRT_OFFSET
end

-- Formata unix UTC como "DD/MM HH:MM BRT"
function M.FormatBRT(utc)
    local brt = utc + M.BRT_OFFSET
    local t = date("!*t", brt)
    return string.format("%02d/%02d %02d:%02d BRT", t.day, t.month, t.hour, t.min)
end

-- Formata duração em segundos como "Xd Yh" / "Xh Ymin" / "Xmin"
function M.FormatDuration(sec)
    sec = math.floor(sec)
    local d = math.floor(sec / 86400)
    local h = math.floor((sec % 86400) / 3600)
    local m = math.floor((sec % 3600) / 60)
    if d > 0 then return string.format("%dd %dh", d, h) end
    if h > 0 then return string.format("%dh %dmin", h, m) end
    return string.format("%dmin", m)
end

return M
