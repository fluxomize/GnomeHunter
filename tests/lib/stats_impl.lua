-- ============================================================================
-- Cópia de BuildStatsReport (GnomeHunter.lua) pra testes standalone.
--
-- MANTER EM SYNC COM GnomeHunter.lua (seção "Estatísticas"). Se mudar a função
-- lá, mude aqui também. O CI em .github/workflows/tests.yml roda os testes em
-- cada push/PR.
-- ============================================================================

local M = {}

M.BRT_OFFSET = -3 * 3600

-- opts: { topN=3, excludeRace="Gnome" }
function M.BuildStatsReport(log, opts)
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
            local brt = k.at + M.BRT_OFFSET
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

return M
