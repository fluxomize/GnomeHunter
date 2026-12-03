-- ============================================================================
-- Teste de regressão: SafeChat
--
-- Protege contra o bug da v2.8.1 onde uma falha de SendChatMessage (rate
-- limit / char bloqueado / taint) derrubava o fluxo chamador (RegisterKill,
-- PublishRankingToGuild) e disparava a dialog genérica "Interface action
-- failed because of an AddOn", sem dar pista do erro real.
-- ============================================================================

package.path = package.path .. ";./tests/?.lua;./tests/lib/?.lua"

local mocks = require("mocks")
mocks.install()
local SC = require("safechat_impl")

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

local function assertTrue(cond, label)
    assertEq(cond and true or false, true, label)
end

local function section(name)
    io.write("\n[" .. name .. "]\n")
end

-- Injeta nossa Print mock no SafeChat
SC.Print = function(msg) table.insert(mocks.printedLines, msg) end

-- =========================================================================
-- Caminho feliz: envio simples não erra, mensagem vai pro channel
-- =========================================================================
section("Caminho feliz")
mocks.reset()
SC.resetThrottle()
SC.SafeChat("ola mundo", "GUILD")
assertEq(#mocks.sentChatMessages, 1, "uma mensagem enviada")
assertEq(mocks.sentChatMessages[1].msg, "ola mundo", "msg preservada")
assertEq(mocks.sentChatMessages[1].channel, "GUILD", "canal preservado")
assertEq(#mocks.printedLines, 0, "nada impresso no chat local")

-- =========================================================================
-- Escape de pipe: | -> ||
-- =========================================================================
section("Escape de |")
mocks.reset()
SC.resetThrottle()
SC.SafeChat("abc | def", "GUILD")
assertEq(mocks.sentChatMessages[1].msg, "abc || def", "pipe escapado")

-- =========================================================================
-- Falha de SendChatMessage: NÃO propaga, MOSTRA erro local
-- (anti-regressão: era isso que quebrava o kill announcer)
-- =========================================================================
section("Falha de SendChatMessage (anti-regressão v2.8.2)")
mocks.reset()
SC.resetThrottle()
mocks.sendChatShouldError = true
local ok = pcall(SC.SafeChat, "msg que vai falhar", "GUILD")
assertTrue(ok, "SafeChat NÃO propaga erro (não quebra o chamador)")
assertEq(#mocks.printedLines, 3, "imprime 3 linhas de diagnóstico no chat local")
assertTrue(string.find(mocks.printedLines[1] or "", "SafeChat falhou") ~= nil,
    "linha 1 tem 'SafeChat falhou'")
assertTrue(string.find(mocks.printedLines[2] or "", "msg:") ~= nil,
    "linha 2 tem a msg truncada")
assertTrue(string.find(mocks.printedLines[3] or "", "canal:") ~= nil,
    "linha 3 tem o canal")

-- =========================================================================
-- Throttle: segunda falha dentro de 10s NÃO reimprime
-- =========================================================================
section("Throttle de 10s entre prints de erro")
mocks.reset()
SC.resetThrottle()
mocks.sendChatShouldError = true

mocks.fakeGameTime = 0
SC.SafeChat("falha 1", "GUILD")
assertEq(#mocks.printedLines, 3, "primeira falha imprime 3 linhas")

mocks.fakeGameTime = 5   -- 5s depois: dentro do throttle
SC.SafeChat("falha 2", "GUILD")
assertEq(#mocks.printedLines, 3, "segunda falha 5s depois NÃO reimprime (throttled)")

mocks.fakeGameTime = 11  -- 11s depois: fora do throttle
SC.SafeChat("falha 3", "GUILD")
assertEq(#mocks.printedLines, 6, "terceira falha 11s depois reimprime (fora do throttle)")

-- =========================================================================
-- msg nil não faz nada (nem envia nem erra)
-- =========================================================================
section("msg nil é no-op")
mocks.reset()
SC.resetThrottle()
SC.SafeChat(nil, "GUILD")
assertEq(#mocks.sentChatMessages, 0, "nada enviado")
assertEq(#mocks.printedLines, 0, "nada impresso")

-- =========================================================================
-- msg longa é truncada no diagnóstico (120 chars)
-- =========================================================================
section("Diagnóstico de msg longa é truncado a 120 chars")
mocks.reset()
SC.resetThrottle()
mocks.sendChatShouldError = true
local longMsg = string.rep("A", 300)
SC.SafeChat(longMsg, "GUILD")
local msgLine = mocks.printedLines[2] or ""
-- A linha diagnóstico tem formato "|cFF888888  msg: XXXXX|r" — a parte da msg truncada ≤ 120
local truncated = string.match(msgLine, "msg:%s(.-)|r") or ""
assertTrue(#truncated <= 120, string.format("truncado (%d chars <= 120)", #truncated))

-- =========================================================================
-- v2.9.0: truncation de mensagem acima de 240 bytes ANTES do send
-- (margem defensiva pro limite de 255 do WoW)
-- =========================================================================
section("v2.9.0 - truncation em mensagens >240 bytes")
mocks.reset()
SC.resetThrottle()
local longStr = string.rep("A", 300)
SC.SafeChat(longStr, "GUILD")
assertEq(#mocks.sentChatMessages, 1, "uma mensagem enviada")
local sent = mocks.sentChatMessages[1].msg
assertTrue(#sent <= 240, string.format("msg truncada para <= 240 (ficou %d)", #sent))
assertTrue(sent:sub(-3) == "...", "mensagem truncada termina com '...'")

-- Mensagem no limite exato (240 chars) não deve ser truncada
mocks.reset()
SC.resetThrottle()
SC.SafeChat(string.rep("B", 240), "GUILD")
assertEq(#mocks.sentChatMessages[1].msg, 240, "mensagem de 240 bytes passa inteira")

-- Mensagem com 241 chars DEVE ser truncada
mocks.reset()
SC.resetThrottle()
SC.SafeChat(string.rep("C", 241), "GUILD")
assertTrue(#mocks.sentChatMessages[1].msg <= 240, "mensagem de 241 bytes é truncada")

-- =========================================================================
-- v2.9.0: guards de tipo inválido
-- =========================================================================
section("v2.9.0 - guards de tipo inválido")
mocks.reset()
SC.resetThrottle()

SC.SafeChat(nil, "GUILD")
assertEq(#mocks.sentChatMessages, 0, "msg nil = no-op (nada enviado)")

SC.SafeChat("ola", nil)
assertEq(#mocks.sentChatMessages, 0, "canal nil = no-op")

SC.SafeChat("ola", "")
assertEq(#mocks.sentChatMessages, 0, "canal vazio = no-op")

SC.SafeChat("", "GUILD")
assertEq(#mocks.sentChatMessages, 0, "msg vazia = no-op")

SC.SafeChat(123, "GUILD")
assertEq(#mocks.sentChatMessages, 0, "msg numero = no-op")

SC.SafeChat({}, "GUILD")
assertEq(#mocks.sentChatMessages, 0, "msg tabela = no-op")

-- =========================================================================
io.write("\n")
if failures == 0 then
    io.write("[test_safechat] PASS (todos os asserts passaram)\n")
    os.exit(0)
else
    io.write(string.format("[test_safechat] FAIL (%d assert(s) falharam)\n", failures))
    os.exit(1)
end
