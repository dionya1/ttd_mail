```lua
getgenv().AutoMailSettings = {
    AutoWalk = true,
    AntiAfk = true,
    AutoSend = true,
    mingems = 1000000,
    user_receivers = { "user1", "user2" },
    sendMessage = "gift",
}
loadstring(game:HttpGet("https://raw.githubusercontent.com/dionya1/ttd_mail/refs/heads/main/ttd_automail.lua"))()
```
