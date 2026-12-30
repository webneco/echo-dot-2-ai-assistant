# Contributing

Thank you for helping. You do not need to write code. **The most useful thing is a report from your own Echo Dot 2**, good or bad.

## Tell us how it went

[Open an issue](https://github.com/webneco/echo-dot-2-ai-assistant/issues/new/choose) and choose a form:

- **It worked / it did not work on my Echo**
- **Bug**, for a mistake in the scripts or in the guide

Leave out your keys, tokens, IP and MAC addresses and your Wi-Fi name. Look at screenshots too.

Questions about the unlock belong to [firebreak](https://github.com/bboe/firebreak). Questions about the software on the Echo belong to [echo-dot-assist](https://github.com/Gamer92000/echo-dot-assist).

## Change something

1. Fork the repo and make a branch.
2. Make one change at a time.
3. Run the tests. They need only Windows, and they do not touch your Echo or your Home Assistant:
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\tests\run-tests.ps1
   ```
4. Open a pull request. Say what you tested on a real device and what you did not.

## Rules

- **Never automate the unlock.** The scripts do not run `adb` or firebreak. A person does that step.
- **Ask before changing something** on the PC of the user. The dry run changes nothing, and the doctor only reads.
- **Keys and tokens** are never shown and never written to a file.
- **No code from other projects and no Amazon software** in this repo. Link to it and name the author.
- **Write only what you have checked.** Mark what was not tested on a real device.
- **Use plain, simple English** and only plain ASCII characters. A test checks the characters.
- **Scripts must run in Windows PowerShell 5.1**, which is part of Windows 11.

Your contribution is under the [MIT licence](LICENSE), like the rest of the project.
