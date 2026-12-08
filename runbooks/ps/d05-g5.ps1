# d05-g5.ps1 — PD-40: o X-Request-Id da aplicação passa pelo Kong até o vLLM? (notebook, depois do Bloco G5)
# Gerado de runbooks/acesso-aplicacoes-d05.md (Bloco G5). Rode como arquivo, sem colar no terminal:
#   pwsh -ExecutionPolicy Bypass -File C:\www\vllm-master\runbooks\ps\d05-g5.ps1
# Usa a chave do wsantos copiada pelo E1 ($env:USERPROFILE\.vllm-estudo). Uma chamada só, com
# X-Request-Id pd40-<data-hora>; a conferência no log do vLLM é o G5-ver, em sabdiia01.

$d = "$env:USERPROFILE\.vllm-estudo"; $f = "$d\d05-chave-wsantos.env"
if (-not (Test-Path $f)) { "ABORTA: $f não existe (rode antes o E1, que copia a chave)"; return }
$c = Get-Content $f -Raw | ConvertFrom-StringData
$id = "pd40-$(Get-Date -Format yyyyMMdd-HHmmss)"
[IO.File]::WriteAllText("$d\h-g5.txt",
  "apikey: $($c.CHAVE_KONG)`nAuthorization: Bearer $($c.CHAVE_VLLM)`nX-Request-Id: $id`n")
[IO.File]::WriteAllText("$d\corpo-g5.json", '{"model":"' + $c.MODELO + '","max_tokens":10,"temperature":0,' +
  '"messages":[{"role":"user","content":"Qual a capital do Brasil? Responda com uma palavra."}]}')
$r = "C:\www\vllm-master"
$dir = if (Test-Path "$r\logs-analysis") { "$r\logs-analysis" } else { [Environment]::GetFolderPath('Desktop') }
$log = Join-Path $dir "d05-g5-kong-$($env:COMPUTERNAME.ToLower())-$(Get-Date -Format yyyy-MM-dd-HHmm).log"
& {
  "== $env:COMPUTERNAME  $(Get-Date -Format o)  G5: X-Request-Id $id pelo Kong, consumidor $($c.CONSUMIDOR)"
  Remove-Item "$d\resp-g5.txt" -ErrorAction SilentlyContinue
  $h = & curl.exe -sk -m 60 -D - -o "$d\resp-g5.txt" -H "@$d\h-g5.txt" -H "Content-Type: application/json" `
    --data-binary "@$d\corpo-g5.json" "$($c.BASE_URL)/chat/completions"
  "### 1. cabeçalhos da resposta (status e IDs)"
  $h | Where-Object { $_ -match '^HTTP|request-id|^x-kong' }
  "### 2. id no corpo da resposta"
  $b = Get-Content "$d\resp-g5.txt" -Raw -ErrorAction SilentlyContinue
  try { $j = $b | ConvertFrom-Json; "id: $($j.id)"; "resposta: $($j.choices[0].message.content)" }
  catch { "corpo não é JSON: $b" }
  "### 3. leitura"
  "enviado: X-Request-Id: $id"
  "passou pelo Kong se o id do corpo for chatcmpl-$id [hipótese: o id do corpo é o ID da requisição]"
  "confirme no log do vLLM com o G5-ver, em sabdiia01"
  "== fim $(Get-Date -Format o)"
} *>&1 | Tee-Object -FilePath $log
Remove-Item "$d\h-g5.txt" -ErrorAction SilentlyContinue
"log: $log"
