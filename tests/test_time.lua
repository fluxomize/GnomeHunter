-- ============================================================================
-- Teste de regressão: ParseBRTDateTime / UtcTableToEpoch / FormatBRT
--
-- Protege contra o bug da v2.8.0 onde o offset de fuso era aplicado 2x em SO
-- com relógio em Brasília (BRT), fazendo "17:00" virar "23:00 BRT" no evento.
--
-- Estratégia:
--   * Round-trip (Parse -> Format == entrada) elimina dependência de valores
--     mágicos de epoch e cobre o bug diretamente: no addon buggy, "17:00"
--     virava "23:00 BRT" no FormatBRT subsequente.
--   * Diferenças (parse(B) - parse(A) == delta_esperado) cobrem a aritmética.
--   * Independência do SO: rodamos o mesmo teste com osOffset diferente
--     (BRT, UTC, Tokyo); o resultado tem que ser idêntico.
-- ============================================================================

package.path = package.path .. ";./tests/?.lua;./tests/lib/?.lua"

local mocks = require("mocks")
mocks.install()
local T = require("time_impl")

local failures = 0
local function assertEq(actual, expected, label)
    if actual ~= expected then
        io.write(string.format("  FAIL  %s\n    expected: %s\n    got:      %s\n",
            label, tostring(expected), tostring(actual)))
        failures = failures + 1
    else
        io.write(string.format("  ok    %s\n", label))
    end
end

local function section(name)
    io.write("\n[" .. name .. "]\n")
end

-- =========================================================================
-- Round-trip cobre o bug da v2.8.0 diretamente.
-- No addon buggy, Parse(X) -> Format(...) devolvia (X + 6h BRT) em SO BRT.
-- =========================================================================
local function roundtripTest(scenario, osOffset)
    section(string.format("Round-trip Parse->Format (%s, osOffset=%d)", scenario, osOffset))
    mocks.reset()
    mocks.osOffset = osOffset

    local cases = {
        { "2026-11-28 17:00", "28/11 17:00 BRT" },  -- caso real do bug
        { "2026-11-28 22:00", "28/11 22:00 BRT" },  -- próximo da meia-noite UTC
        { "2026-11-28 00:00", "28/11 00:00 BRT" },  -- meia-noite BRT = 03:00 UTC
        { "2026-11-28 23:59", "28/11 23:59 BRT" },  -- fim do dia
        { "2026-01-01 05:00", "01/01 05:00 BRT" },  -- ano novo
        { "2026-02-28 12:34", "28/02 12:34 BRT" },  -- data de borda
    }
    for _, c in ipairs(cases) do
        local input, expectedFormatted = c[1], c[2]
        local epoch = T.ParseBRTDateTime(input)
        assertEq(T.FormatBRT(epoch), expectedFormatted,
            string.format("round-trip %q -> %q", input, expectedFormatted))
    end
end

roundtripTest("SO em BRT (-3h) — caso do bug",   -10800)
roundtripTest("SO em UTC (0)",                    0)
roundtripTest("SO em Tokyo (+9h)",                9 * 3600)
roundtripTest("SO em Honolulu (-10h)",           -10 * 3600)

-- =========================================================================
-- Aritmética: duas datas devem ter a diferença correta em segundos.
-- =========================================================================
section("Diferenças em segundos independem do SO")
for _, off in ipairs({ -10800, 0, 9 * 3600 }) do
    mocks.reset()
    mocks.osOffset = off
    local a = T.ParseBRTDateTime("2026-11-28 17:00")
    local b = T.ParseBRTDateTime("2026-11-28 22:00")
    assertEq(b - a, 5 * 3600,
        string.format("17:00 -> 22:00 BRT = 5h (osOffset=%d)", off))

    local c = T.ParseBRTDateTime("2026-11-28 00:00")
    local d = T.ParseBRTDateTime("2026-11-29 00:00")
    assertEq(d - c, 86400,
        string.format("00:00 -> 00:00 do dia seguinte = 24h (osOffset=%d)", off))
end

-- =========================================================================
-- O VALOR DO EPOCH tem que ser o MESMO em qualquer SO (prova independência).
-- =========================================================================
section("Mesmo instante BRT -> mesmo epoch em qualquer SO")
mocks.reset(); mocks.osOffset = -10800
local epochBRT   = T.ParseBRTDateTime("2026-11-28 17:00")
mocks.reset(); mocks.osOffset = 0
local epochUTC   = T.ParseBRTDateTime("2026-11-28 17:00")
mocks.reset(); mocks.osOffset = 9 * 3600
local epochTokyo = T.ParseBRTDateTime("2026-11-28 17:00")
assertEq(epochUTC,   epochBRT,   "SO UTC bate com SO BRT")
assertEq(epochTokyo, epochBRT,   "SO Tokyo bate com SO BRT")

-- =========================================================================
-- Regressão específica: em SO BRT, uma entrada era deslocada +6h.
-- Garante que isso não volta.
-- =========================================================================
section("Anti-regressão v2.8.0 (bug de +6h em SO BRT)")
mocks.reset(); mocks.osOffset = -10800
local got = T.FormatBRT(T.ParseBRTDateTime("2026-11-28 17:00"))
assertEq(got, "28/11 17:00 BRT",
    "17:00 BRT NUNCA deve virar 23:00 BRT (bug da v2.8.0)")

-- =========================================================================
-- Entradas inválidas: devem retornar nil (não jogar exceção)
-- =========================================================================
section("Entradas inválidas -> nil")
mocks.reset(); mocks.osOffset = -10800
assertEq(T.ParseBRTDateTime(""),                 nil, "string vazia")
assertEq(T.ParseBRTDateTime(nil),                nil, "nil")
assertEq(T.ParseBRTDateTime("2026-11-28"),       nil, "sem hora")
assertEq(T.ParseBRTDateTime("28/11/2026 17:00"), nil, "formato pt-BR")
assertEq(T.ParseBRTDateTime("2026-13-01 17:00"), nil, "mês 13")
assertEq(T.ParseBRTDateTime("2026-11-32 17:00"), nil, "dia 32")
assertEq(T.ParseBRTDateTime("2026-11-28 25:00"), nil, "hora 25")
assertEq(T.ParseBRTDateTime("2026-11-28 17:60"), nil, "minuto 60")
assertEq(T.ParseBRTDateTime("2026-11-28 7:00"),  nil, "hora com 1 dígito")

-- =========================================================================
-- FormatDuration
-- =========================================================================
section("FormatDuration")
assertEq(T.FormatDuration(30),    "0min",    "<1min arredonda pra 0min")
assertEq(T.FormatDuration(90),    "1min",    "90s = 1min")
assertEq(T.FormatDuration(3600),  "1h 0min", "1h")
assertEq(T.FormatDuration(3900),  "1h 5min", "1h5min")
assertEq(T.FormatDuration(86400), "1d 0h",   "24h = 1 dia")
assertEq(T.FormatDuration(90000), "1d 1h",   "25h")

-- =========================================================================
io.write("\n")
if failures == 0 then
    io.write("[test_time] PASS (todos os asserts passaram)\n")
    os.exit(0)
else
    io.write(string.format("[test_time] FAIL (%d assert(s) falharam)\n", failures))
    os.exit(1)
end
