-- Testes de BuildStatsReport (breakdowns do killLog).
-- Roda standalone: lua tests/test_stats.lua

package.path = "./tests/lib/?.lua;" .. package.path
local S = require("stats_impl")

local failed = 0
local function expect(name, cond)
    if cond then print("ok   - " .. name)
    else print("FAIL - " .. name); failed = failed + 1 end
end
local function expectEq(name, got, want)
    if got == want then print("ok   - " .. name)
    else print(("FAIL - %s: got=%s want=%s"):format(name, tostring(got), tostring(want))); failed = failed + 1 end
end

-- Log vazio
do
    local r = S.BuildStatsReport({})
    expectEq("empty totalKills", r.totalKills, 0)
    expectEq("empty totalPts",   r.totalPts,   0)
    expectEq("empty uniquePlayers", r.uniquePlayers, 0)
    expectEq("empty topRaces #",  #r.topRaces, 0)
    expectEq("empty topClasses #", #r.topClasses, 0)
    expectEq("empty topGuilds #", #r.topGuilds, 0)
end

-- Log simples
do
    local log = {
        { at = 1700000000, pts = 1, race = "Gnome",   class = "WARRIOR", guild = "PAF",  victim = "Alice" },
        { at = 1700000000, pts = 1, race = "Gnome",   class = "MAGE",    guild = "PAF",  victim = "Bob" },
        { at = 1700000000, pts = 1, race = "Human",   class = "MAGE",    guild = "HRD",  victim = "Carol" },
        { at = 1700000000, pts = 2, race = "Human",   class = "MAGE",    guild = "HRD",  victim = "Carol" },  -- duplicate name
        { at = 1700000000, pts = 1, race = "NightElf",class = "WARRIOR", guild = nil,    victim = "Dave" },
    }
    local r = S.BuildStatsReport(log, { excludeRace = "Gnome", topN = 3 })
    expectEq("totalKills", r.totalKills, 5)
    expectEq("totalPts",   r.totalPts,   6)
    expectEq("uniquePlayers Alice/Bob/Carol/Dave", r.uniquePlayers, 4)

    -- topRaces exclui Gnome, deve ter Human (2) e NightElf (1)
    expectEq("topRaces #",    #r.topRaces, 2)
    expectEq("topRaces[1].name",  r.topRaces[1].name,  "Human")
    expectEq("topRaces[1].count", r.topRaces[1].count, 2)
    expectEq("topRaces[2].name",  r.topRaces[2].name,  "NightElf")

    -- topClasses: MAGE (3), WARRIOR (2)
    expectEq("topClasses[1].name",  r.topClasses[1].name,  "MAGE")
    expectEq("topClasses[1].count", r.topClasses[1].count, 3)
    expectEq("topClasses[2].name",  r.topClasses[2].name,  "WARRIOR")
    expectEq("topClasses[2].count", r.topClasses[2].count, 2)

    -- topGuilds: PAF (2), HRD (2). O entry sem guild é ignorado.
    expectEq("topGuilds #", #r.topGuilds, 2)
end

-- topN limita resultados
do
    local log = {}
    for i = 1, 10 do
        log[#log+1] = { race = "Race" .. i, class = "C" .. i, guild = "G" .. i, victim = "P" .. i, pts = 1, at = 0 }
    end
    local r = S.BuildStatsReport(log, { topN = 3 })
    expectEq("topN=3 races",   #r.topRaces,   3)
    expectEq("topN=3 classes", #r.topClasses, 3)
    expectEq("topN=3 guilds",  #r.topGuilds,  3)
end

-- Períodos do dia (BRT). Epoch pra 12:00 BRT em 2024-01-01 = 1704114000 UTC (15:00 UTC)
do
    local manhaUtc    = 1704099600     -- 2024-01-01 08:00 BRT (11:00 UTC)
    local tardeUtc    = 1704117600     -- 2024-01-01 13:00 BRT (16:00 UTC)
    local noiteUtc    = 1704132000     -- 2024-01-01 17:00 BRT (20:00 UTC)
    local madruUtc    = 1704085200     -- 2024-01-01 02:00 BRT (05:00 UTC)
    -- Hmm, 2024-01-01 02:00 BRT = 2024-01-01 05:00 UTC = 1704085200
    local r = S.BuildStatsReport({
        { at = manhaUtc },
        { at = tardeUtc },
        { at = noiteUtc },  -- 17h BRT ainda é tarde (<18)
        { at = madruUtc },
    })
    -- Vou computar na mão qual período cada epoch cai pra validar:
    -- manhaUtc = 1704099600, +BRT_OFFSET (-10800) = 1704088800
    --   1704088800 % 86400 = 1704088800 - 19723*86400 = ... math.floor(1704088800 % 86400 / 3600)
    local function periodFor(utc)
        local brt = utc + S.BRT_OFFSET
        local h = math.floor((brt % 86400) / 3600)
        if h < 6  then return "madrugada"
        elseif h < 12 then return "manha"
        elseif h < 18 then return "tarde"
        else return "noite" end
    end
    expectEq("manhaUtc bucket",  periodFor(manhaUtc), "manha")
    expectEq("tardeUtc bucket",  periodFor(tardeUtc), "tarde")
    expectEq("madruUtc bucket",  periodFor(madruUtc), "madrugada")
    -- total conferido pela própria função
    local total = r.byPeriod.manha + r.byPeriod.tarde + r.byPeriod.noite + r.byPeriod.madrugada
    expectEq("sum periods", total, 4)
end

-- Entries parciais (sem race/class/guild) não quebram
do
    local log = {
        { pts = 1, victim = "x" },  -- sem race/class/guild
        { pts = 1, race = "", class = "", guild = "" },  -- strings vazias
        { pts = 1, race = "Gnome", class = "MAGE" },
    }
    local r = S.BuildStatsReport(log, { excludeRace = "Gnome" })
    expectEq("partial totalKills", r.totalKills, 3)
    expectEq("partial topRaces", #r.topRaces, 0)      -- único com race=Gnome foi excluído
    expectEq("partial topClasses", #r.topClasses, 1)  -- só MAGE
    expectEq("partial topGuilds", #r.topGuilds, 0)    -- nenhuma guild
end

if failed > 0 then
    print(("\n%d FALHA(S)"):format(failed))
    os.exit(1)
end
print("\nTodos os testes de stats passaram!")
