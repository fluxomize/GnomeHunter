# Testes de regressão

Testes rodam em **Lua 5.1** standalone (mesma versão que o WoW usa). A API do WoW/Blizzard é mockada em `tests/mocks.lua`.

## Rodar localmente

```sh
# da raiz do repositório
lua tests/test_time.lua
lua tests/test_safechat.lua
# ou tudo de uma vez:
lua tests/run.lua
```

PowerShell:

```powershell
lua.exe tests/test_time.lua
lua.exe tests/test_safechat.lua
```

Se você não tem Lua 5.1 instalado:

```powershell
# Chocolatey
choco install lua

# Scoop
scoop install lua

# Manual: baixe em https://lua.org/download.html ou use Lua 5.1 do LuaBinaries
```

## O que está coberto

### `test_time.lua` — conversão BRT ↔ UTC
Protege contra o bug da **v2.8.0** onde digitar `17:00` no criador de evento gerava um evento às `23:00 BRT` quando o SO do cliente estava no fuso de Brasília (BRT, UTC-3).

- **Round-trip**: `Parse("YYYY-MM-DD HH:MM") -> Format() == "DD/MM HH:MM BRT"` em 4 fusos de SO diferentes (BRT, UTC, Tokyo, Honolulu) — mesma entrada, mesmo resultado
- **Aritmética**: diferença entre dois instantes BRT é o delta correto em segundos
- **Invariância de SO**: mesmo instante BRT gera o mesmo epoch UTC em qualquer SO
- **Anti-regressão explícita**: `17:00 BRT` em SO BRT NUNCA pode virar `23:00 BRT` (assinatura exata do bug da v2.8.0)
- Entradas inválidas (formato errado, mês 13, dia 32, hora 25, minuto 60) → `nil` em vez de exceção
- `FormatDuration` em escalas de minutos, horas e dias

### `test_safechat.lua` — robustez do envio de chat
Protege contra o bug da **v2.8.1** onde uma falha no `SendChatMessage` (rate-limit, char bloqueado, taint) derrubava o chamador inteiro (`RegisterKill`, `PublishRankingToGuild`) e disparava a dialog genérica "Interface action failed because of an AddOn".

- Caminho feliz: mensagem simples vai pra o canal, sem imprimir nada local
- Escape de pipe: `|` vira `||` (exigido pelo WoW)
- **Falha de `SendChatMessage` NÃO propaga erro** pro chamador (anti-regressão v2.8.2)
- Em caso de falha, imprime 3 linhas de diagnóstico no chat local (erro, msg truncada, canal)
- **Throttle de 10s** entre prints de erro pra não floodar o chat
- `msg = nil` é no-op (nem envia nem erra)
- Diagnóstico de msg longa é truncado a 120 chars

## Sincronização com o addon

Os arquivos em `tests/lib/` são **cópias** das funções correspondentes de `GnomeHunter.lua`. Se você mudar a lógica no addon, atualize a cópia aqui também. O CI (`.github/workflows/tests.yml`) roda esses testes em todo push e PR, então divergências aparecem antes do merge.

A alternativa estruturalmente mais limpa seria extrair essas funções pra módulos separados incluídos no `.toc`, permitindo os testes importarem direto. Isso pode ser feito num refactor futuro — por enquanto a duplicação consciente é pragmática pra um projeto pequeno.

## Adicionar um novo teste

1. Criar `tests/test_<nome>.lua` seguindo o padrão (`require("mocks")`, `require("<impl>")`, `assertEq`, `os.exit` com status).
2. Adicionar `os.execute("lua tests/test_<nome>.lua")` em `tests/run.lua`.
3. Adicionar `lua tests/test_<nome>.lua` em `.github/workflows/tests.yml`.
