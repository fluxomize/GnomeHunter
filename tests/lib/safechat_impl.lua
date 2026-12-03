-- ============================================================================
-- SafeChat do GnomeHunter.
--
-- MANTER EM SYNC COM GnomeHunter.lua (seção "SafeChat").
-- Esta é uma cópia pra fins de teste. O CI em .github/workflows/tests.yml
-- roda os testes em cada push/PR.
-- ============================================================================

local M = {}

-- `Print` é injetado pelos testes pra capturar as mensagens de erro.
-- No addon real, é a função Print local que escreve no DEFAULT_CHAT_FRAME.
M.Print = function(msg) end

-- -math.huge garante que a primeira falha sempre imprime, mesmo logo após
-- o login (quando GetTime() ainda é 0 ou perto disso).
local CHAT_MSG_MAX = 240
local lastSafeChatErrorPrintAt = -math.huge

function M.SafeChat(msg, channel)
    if type(msg) ~= "string" or msg == "" then return end
    if type(channel) ~= "string" or channel == "" then return end
    msg = msg:gsub("|", "||")
    if #msg > CHAT_MSG_MAX then
        msg = msg:sub(1, CHAT_MSG_MAX - 3) .. "..."
    end
    local ok, err = pcall(SendChatMessage, msg, channel)
    if not ok then
        local now = GetTime and GetTime() or 0
        if now - lastSafeChatErrorPrintAt >= 10 then
            lastSafeChatErrorPrintAt = now
            M.Print(string.format("|cFFFF4040SafeChat falhou:|r %s", tostring(err)))
            M.Print(string.format("|cFF888888  msg: %s|r", string.sub(msg, 1, 120)))
            M.Print(string.format("|cFF888888  canal: %s|r", tostring(channel)))
        end
    end
end

-- Teste pode resetar o throttle
function M.resetThrottle()
    lastSafeChatErrorPrintAt = -math.huge
end

return M
