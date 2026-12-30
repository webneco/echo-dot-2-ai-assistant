# Troubleshooting

Run the doctor first. It only reads, and it finds most of the problems on this page:

```powershell
powershell -ExecutionPolicy Bypass -File .\doctor.ps1 -EchoIp ECHO-IP
```

Replace the words in capital letters, such as `ECHO-IP` and `YOUR-PC-IP`, with your own values.

"We saw" means that it happened on a real Echo Dot 2. The rest comes from the docs or the source code of the projects.

**Before the install**
- [Echo Dot stays online after deleting its Wi-Fi in the Alexa app](#echo-dot-stays-online-after-deleting-its-wi-fi-in-the-alexa-app)
- [firebreak cannot reach the Echo Dot on Windows 11](#firebreak-cannot-reach-the-echo-dot-on-windows-11)
- [echo-dot-assist setup asks for "Settings to start with" or "Fixed address"](#echo-dot-assist-setup-asks-for-settings-to-start-with-or-fixed-address)

**Home Assistant**
- [Home Assistant in Docker Desktop: localhost:8123 not reachable](#home-assistant-in-docker-desktop-localhost8123-not-reachable)
- [Home Assistant opens on the PC but not on the phone](#home-assistant-opens-on-the-pc-but-not-on-the-phone)

**The Echo**
- [Voice satellite setup fails in Home Assistant](#voice-satellite-setup-fails-in-home-assistant)
- [Echo thinks but never speaks](#echo-thinks-but-never-speaks)
- [Echo Dot shows a red ring right after "Alexa"](#echo-dot-shows-a-red-ring-right-after-alexa)
- [Echo Dot spinning orange ring in Home Assistant](#echo-dot-spinning-orange-ring-in-home-assistant)
- [Echo Dot unavailable in Home Assistant although it is on the Wi-Fi](#echo-dot-unavailable-in-home-assistant-although-it-is-on-the-wi-fi)
- [Invalid encryption key for the Echo Dot in ESPHome](#invalid-encryption-key-for-the-echo-dot-in-esphome)
- [Echo Dot worked yesterday and is silent today](#echo-dot-worked-yesterday-and-is-silent-today)

**Gemini and Claude**
- [Gemini subscription but no API key](#gemini-subscription-but-no-api-key)
- [AI Studio says "Failed to create project"](#ai-studio-says-failed-to-create-project)
- [Assistant named Gemini gives only simple answers](#assistant-named-gemini-gives-only-simple-answers)
- [Claude in Home Assistant knows no current news](#claude-in-home-assistant-knows-no-current-news)

## Echo Dot stays online after deleting its Wi-Fi in the Alexa app

**Cause:** we saw that deleting the Wi-Fi in the Alexa app does not take the Echo offline. It keeps the Wi-Fi by itself.

**Fix:** do a factory reset. Hold the action button (the one with the dot) for about 20 to 25 seconds. Do not set the Echo up again in the Alexa app.

This is only for an Echo with Amazon's software. With the new software, hold the button for 10 seconds and never for more than 20.

## firebreak cannot reach the Echo Dot on Windows 11

**Cause:** usually the cable, the USB port or the drivers. firebreak's docs also say that its USB driver UsbDk is reported broken on Windows 11 25H2, and that Windows on ARM has no fitting drivers.

**Fix:**

1. Use a cable that carries data, and a USB port on the PC itself.
2. Do the one-time Windows setup in [firebreak's README](https://github.com/bboe/firebreak#readme) again. Then open a **new** administrator window.
3. Look at the ring. Green means that the Echo is ready. Solid blue means a bad cable or port, or missing drivers.
4. Try another PC with Windows 11 23H2, or a PC started from a Linux USB stick.
5. Read [firebreak's own troubleshooting page](https://github.com/bboe/firebreak/blob/main/docs/troubleshooting.md).

## echo-dot-assist setup asks for "Settings to start with" or "Fixed address"

**What to answer:**

- **Wi-Fi name:** type it exactly as it is listed. Capital letters and spaces count.
- **Wi-Fi password:** you see nothing while you type.
- **Settings to start with:** press Enter.
- **Fixed address:** press Enter.

If it stops, run `scripts/setup.sh biscuit` again in Git Bash. It goes on where it stopped.

## Home Assistant in Docker Desktop: localhost:8123 not reachable

**Cause 1:** the container uses `--network=host`. We saw that `localhost:8123` is then unreachable with Docker Desktop for Windows. A port mapping worked.

**Fix:** a container cannot get a port mapping later. You make a new one with the same data.

1. Look where your data is. Find the entry with `/config` and note its `Name` (a volume) or its `Source` (a folder):
   ```powershell
   docker inspect homeassistant --format "{{json .Mounts}}"
   ```
2. Stop the old container and keep it under another name:
   ```powershell
   docker stop homeassistant
   docker update --restart no homeassistant
   docker rename homeassistant homeassistant-old
   ```
3. Start a new one. Put your volume name or folder in place of `YOUR-DATA`:
   ```powershell
   docker run -d --name homeassistant --restart unless-stopped --stop-timeout 60 -p 8123:8123 -v YOUR-DATA:/config ghcr.io/home-assistant/home-assistant:stable
   ```
4. Open <http://localhost:8123>. If your settings are there, you can delete the old container: `docker rm homeassistant-old`.

Never run both containers at the same time with the same data.

**Cause 2:** Docker Desktop is not running, or the container is stopped.

**Fix:** start Docker Desktop, then run `docker start homeassistant`.

**Cause 3:** Home Assistant is still starting. The first start takes some minutes.

**Fix:** wait, then look at `docker logs homeassistant`.

## Home Assistant opens on the PC but not on the phone

**Cause:** a firewall blocks other devices. The Echo has the same problem as your phone.

**Fix:**

1. Run `setup.ps1 -StartAt network`. It asks before it adds a rule for private networks.
2. Your home network must be a private network in Windows: **Settings > Network & internet > your connection > Private network**.
3. If a rule **blocks** Docker, disable it in **Windows Defender Firewall with Advanced Security > Inbound Rules**. A block beats every allow rule.
4. If your antivirus program has its own firewall, it decides instead of Windows. Allow TCP port 8123 for your home network there.
5. Check that the phone and the PC are in the same network, not in a guest Wi-Fi.

## Voice satellite setup fails in Home Assistant

**Cause and fix:** the same as in the next point. Home Assistant gives the Echo an address that it cannot reach.

## Echo thinks but never speaks

**Cause:** we saw this together with a failed voice satellite setup. Home Assistant tells the Echo where to fetch the spoken answer. In Docker it offers the address of its container, which starts with `172.`. Only the PC can reach that address. We had set only the **Internet** address. The **Local network** address was still on **Automatic**.

**Fix:**

1. In Home Assistant open **Settings > System > Network**.
2. Under **Home Assistant URL**, turn off **Automatic** for **Local network**.
3. Enter `http://YOUR-PC-IP:8123` and save.

Or run `setup.ps1 -StartAt assist`, which does the same.

**Still silent?** Open `http://YOUR-PC-IP:8123` on your phone. If it does not open, see [the firewall](#home-assistant-opens-on-the-pc-but-not-on-the-phone). Also check the volume of the Echo.

## Echo Dot shows a red ring right after "Alexa"

**Cause:** we saw this when the assistant in Home Assistant had no speech-to-text and no text-to-speech engine. It could not hear and not speak.

**Fix:**

1. Open **Settings > Voice assistants** and click your preferred assistant.
2. Under **Speech-to-text** choose **Google AI STT**.
3. Under **Text-to-speech** choose **Google Translate**.
4. Click **Update**.

Or run `setup.ps1 -StartAt assist`, which makes a complete assistant.

If the ring is red **all the time**, the microphones are off. Press the microphone button.

## Echo Dot spinning orange ring in Home Assistant

**Cause:** we saw this when the Echo had dropped off the Wi-Fi. A new Echo that is not yet added to Home Assistant shows the same ring.

**Fix:** let it join the Wi-Fi again.

1. Take the Echo off its power adapter and connect it to the PC with the USB data cable.
2. Open **Git Bash** and run:
   ```sh
   cd ~/echo-dot-assist
   MSYS_NO_PATHCONV=1 scripts/wifi-join.sh
   ```
3. Put the Echo back on its power adapter.
4. If it is still unavailable in Home Assistant, go on with the next point.

`MSYS_NO_PATHCONV=1` is needed here. Without it, Git Bash changes paths on the Echo such as `/data/...` into Windows paths, and the script fails. The big setup script sets this by itself. This small one does not.

The script reads the Wi-Fi name and password from `secrets/wifi.conf` in that folder. The setup of the Echo software made that file. Do not share it.

If it happens often, move the Echo closer to the router.

## Echo Dot unavailable in Home Assistant although it is on the Wi-Fi

**Cause:** Home Assistant and the Echo no longer agree about the encryption. We saw this after the Echo had been off the Wi-Fi. The log of the Echo said that it refused a plaintext connection because it has a key.

**Fix:** reload the entry.

1. Open **Settings > Devices & services > ESPHome**.
2. Click the three dots next to the Echo, then **Reload**.

`setup.ps1 -StartAt assist` does this by itself if the Echo stays unavailable.

## Invalid encryption key for the Echo Dot in ESPHome

**Cause:** the Echo was reset, or another Home Assistant gave it a key before.

**Fix:** delete the Echo's device in Home Assistant and add it again: **Add integration > ESPHome**, the IP address of the Echo, port `26053`.

If that does not help, follow "Invalid encryption key" in the [README of echo-dot-assist](https://github.com/Gamer92000/echo-dot-assist#when-something-is-wrong).

## Echo Dot worked yesterday and is silent today

**Cause and fix**, the most likely first:

- **The PC slept or was off.** Set sleep to **Never** when plugged in.
- **Docker Desktop is not running.** Let it start when you sign in.
- **The router gave the PC a new address.** Run `setup.ps1 -StartAt assist` to set the new one. Then reserve the address in the router, so that it stays the same.
- **You reached the free limit of Gemini.** It starts again at midnight Pacific time.
- **Your Claude credit is used up.**

## Gemini subscription but no API key

**Cause:** a subscription to the Gemini app does not include an API key. They are two different things.

**Fix:** make a key in [Google AI Studio](https://aistudio.google.com/app/apikey).

Free or paid depends on the Google Cloud project that the key belongs to, not on the key. A project without billing is free, with limits. A project with billing costs money.

## AI Studio says "Failed to create project"

**Fix:** use a project that you already have.

1. In AI Studio open **Dashboard > Projects**.
2. Click **Import projects**, choose a project **without billing**, and click **Import**.
3. Open **API Keys** and create the key in that project.

Google says that some imported projects must be verified before they can use the free tier.

## Assistant named Gemini gives only simple answers

**Cause:** the name of an assistant is only a name. An assistant that is called "Gemini" is not connected to Gemini by that.

**Fix:** open **Settings > Voice assistants**, click the assistant, and under **Conversation agent** choose **Google AI Conversation** or **Claude conversation**.

## Claude in Home Assistant knows no current news

**Cause:** web search is off by default. Home Assistant also does not always tell the AI today's date, so Claude does not know what "today" is. We saw current news only after web search and web fetch were on and the instructions had the date in them.

**Fix:** follow [Web search for Claude](../README.md#web-search-for-claude) in the README.

If the line with the date is read aloud or shown with its brackets, it was not copied exactly. The two brackets at each end are needed.
