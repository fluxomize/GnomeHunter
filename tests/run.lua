-- Roda todos os testes em sequência. Sai com código != 0 se qualquer um falhar.
-- Uso:  lua tests/run.lua   (da raiz do repositório)

local ok1 = os.execute("lua tests/test_time.lua")
local ok2 = os.execute("lua tests/test_safechat.lua")
local ok3 = os.execute("lua tests/test_stats.lua")

-- Em Lua 5.1 os.execute devolve o status code; em 5.2+ devolve (true/nil, "exit", code).
local function failed(ret)
    if type(ret) == "number" then return ret ~= 0 end
    return not ret
end

if failed(ok1) or failed(ok2) or failed(ok3) then
    print("\n>>> FALHOU")
    os.exit(1)
end
print("\n>>> TUDO PASSOU")
