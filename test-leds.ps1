param(
    [string]$Target = "both",
    [string]$State = "on"
)

function Send-Udp([string]$ip, [int]$port, [string]$cmd) {
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse($ip), $port)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($cmd)
        $udp.Send($bytes, $bytes.Length, $ep) | Out-Null
        $udp.Close()
        Write-Output "Sent $cmd to $ip`:$port -> Success"
    } catch {
        Write-Output "Failed to send $cmd to $ip`:$port - $_"
    }
}

# Upper Camera: 1025q (ON) / 1025k (OFF) on 192.168.2.116:2000
# Lower Camera: 10190q (ON) / 10190k (OFF) on 192.168.1.116:1000

if ($Target -eq "both" -or $Target -eq "upper") {
    $cmd = if ($State -eq "on") { "1025q" } else { "1025k" }
    Send-Udp "192.168.2.116" 2000 $cmd
}

if ($Target -eq "both" -or $Target -eq "lower") {
    $cmd = if ($State -eq "on") { "10190q" } else { "10190k" }
    Send-Udp "192.168.1.116" 1000 $cmd
}
