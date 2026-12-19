<#
.SYNOPSIS
    ssht の PowerShell 版。
    ローカルの .tmux.conf をリモートの tmux に注入してからセッションにアタッチする。

.EXAMPLE
    ssht myserver
    ssht myserver work
    ssht -p 2222 -i ~/.ssh/id_ed25519 user@host work

.NOTES
    notepad $PROFILEを開き、

      [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
      Set-Alias ssht "C:\path\to\ssht.ps1"
      # .tmux.conf を $HOME\.tmux.conf 以外に置いている場合だけ
      $env:SSHT_TMUX_CONF = "C:\path\to\dotfiles\tmux\.tmux.conf"

　　を追加する。
    .tmux.conf の場所: 環境変数 SSHT_TMUX_CONF > $HOME\.tmux.conf の順に探す。
    見つからなければ設定を注入せずに tmux へ接続する。
#>


# ------------------------------------------------------------
# 補助関数
# ------------------------------------------------------------

# sh 用にシングルクォートで安全に囲む
function ConvertTo-ShQuoted([string]$s) {
    return "'" + ($s -replace "'", "'\''") + "'"
}

# 文字列を UTF-8 (LF改行) の base64 に変換
function ConvertTo-Base64Lf([string]$s) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($s -replace "`r", ""))
    return [Convert]::ToBase64String($bytes)
}

# アイコン (Nerd Fonts の文字。Cica に含まれている)
$iconRocket  = [char]0xF427  # nf-oct-rocket
$iconInfo    = [char]0xF05A  # nf-fa-info_circle
$iconWarning = [char]0xF071  # nf-fa-warning

function Exit-WithError([string]$message) {
    Write-Host "$iconWarning  エラー: $message" -ForegroundColor Red
    exit 1
}

# ------------------------------------------------------------
# 引数の解析 (zsh 版 ssht と同じルール)
# ------------------------------------------------------------

# 値を1つ取る ssh の主要オプション (大文字・小文字を区別)
$optsWithValue = @('-B','-b','-c','-D','-E','-e','-F','-I','-i','-J','-L','-l','-m','-O','-o','-P','-p','-R','-S','-W','-w')

$sshOpts    = [System.Collections.Generic.List[string]]::new()
$positional = [System.Collections.Generic.List[string]]::new()
$endOfOpts  = $false

for ($i = 0; $i -lt $args.Count; $i++) {
    $a = [string]$args[$i]

    if ($endOfOpts) { $positional.Add($a); continue }

    if ($a -ceq '--') { $endOfOpts = $true; continue }

    if ($optsWithValue -ccontains $a) {
        if ($i + 1 -ge $args.Count) { Exit-WithError "オプション $a には引数が必要です。" }
        $sshOpts.Add($a)
        $sshOpts.Add([string]$args[++$i])
        continue
    }

    # 引数を取らないフラグ (-v, -4, -A ...) や -p2222 のような結合形式
    if ($a.StartsWith('-')) { $sshOpts.Add($a); continue }

    $positional.Add($a)
}

if ($positional.Count -eq 0) {
    Write-Host "Usage: ssht [ssh_options] <host> [session_name]"
    exit 1
}
if ($positional.Count -gt 2) { Exit-WithError "余分な引数が指定されています: $($positional[2])" }

$target  = $positional[0]
$session = if ($positional.Count -ge 2) { $positional[1] } else { 'tokunaga' }

# ------------------------------------------------------------
# リモートで実行するスクリプトを組み立て
# ------------------------------------------------------------

$tmuxConf = if ($env:SSHT_TMUX_CONF) { $env:SSHT_TMUX_CONF } else { Join-Path $HOME '.tmux.conf' }

$header = @'
rm -f "$0"
ORIGINAL_PATH=$( ${SHELL:-sh} -l -c 'echo $PATH' )
export PATH="$ORIGINAL_PATH"
export TZ="Asia/Tokyo"

if ! command -v tmux >/dev/null 2>&1; then
    echo "⚠️ リモート環境に tmux がインストールされていないため、通常のシェルで接続します。"
    exec ${SHELL:-sh} -l
fi

'@

$sessionLine = "SESSION=$(ConvertTo-ShQuoted $session)`n"

if (Test-Path -LiteralPath $tmuxConf -PathType Leaf) {
    Write-Host "$iconRocket  $target に接続中 (Session: $session / tmux 設定を自動同期しています)..."

    # .tmux.conf をバイト列のまま読み、CR を除いて base64 化 (文字コードに依存しない)
    $confBytes = [System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $tmuxConf).Path) |
        Where-Object { $_ -ne 13 }
    $confB64 = [Convert]::ToBase64String([byte[]]@($confBytes))

    $body = @'
# セッションが存在しない場合のみ新規作成
if ! tmux has-session -t "=$SESSION" 2>/dev/null; then
    tmux new-session -d -s "$SESSION"
fi

# base64 をデコードして設定を適用
if command -v base64 >/dev/null 2>&1; then
    printf '%s' "$CONF_B64" | base64 -d | tmux source-file - 2>/dev/null
elif command -v openssl >/dev/null 2>&1; then
    printf '%s' "$CONF_B64" | openssl base64 -d -A | tmux source-file - 2>/dev/null
fi

# ターゲットセッションにアタッチ
exec tmux -u attach-session -t "=$SESSION"
'@
    $script = $header + $sessionLine + "CONF_B64='$confB64'`n" + $body
}
else {
    Write-Host "$iconInfo  $tmuxConf が見つからないため、通常モードで接続します..."

    $body = @'
exec tmux -u new-session -A -s "$SESSION"
'@
    $script = $header + $sessionLine + $body
}

# ------------------------------------------------------------
# 接続
# ------------------------------------------------------------

# スクリプト全体を base64 にして渡す。
# 二重引用符を含まない1行のコマンドにすることで、Windows のコマンドライン解釈で壊れないようにする。
# リモートでは一時ファイルに書き出して sh で実行する (スクリプト自身が最初に削除する)。
$scriptB64 = ConvertTo-Base64Lf $script
$remoteCmd = "f=`$(mktemp) && echo $scriptB64 | { base64 -d 2>/dev/null || openssl base64 -d -A; } > `$f && exec sh `$f"

$sshArgs = @('-t') + $sshOpts.ToArray() + @($target, $remoteCmd)
& ssh.exe @sshArgs
exit $LASTEXITCODE