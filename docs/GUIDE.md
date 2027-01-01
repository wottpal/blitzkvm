# BlitzKVM guide

How to use the Mac and iPhone apps. Requirements and installation are in the [README](../README.md#requirements).

- [Using the app](#using-the-app): [devices](#devices) · [Device Settings](#device-settings) · [set up the JetKVM](#set-up-the-jetkvm) · [away from home](#away-from-home) · [keyboard and pointer](#keyboard-and-pointer) · [shortcuts for this Mac](#shortcuts-for-this-mac) · [power, disk images, serial](#power-disk-images-serial)
- [View modes](#view-modes): [Match Window](#match-window) · [full screen](#full-screen)
- [Picture](#picture) · [Stream quality](#stream-quality) · [Audio](#audio)
- [Clipboard sync](#clipboard-sync)
- [Remote approvals](#remote-approvals): [set up](#set-up-approvals) · [answer a request](#answer-a-request) · [what an approval does](#what-an-approval-does) · [passwords and devices](#passwords-and-devices)
- [AI agents](#ai-agents)
- [On the iPhone](#on-the-iphone)
- [BlitzKVM firmware](#blitzkvm-firmware)
- [Troubleshooting](#troubleshooting)

## Using the app

### Devices

Device › Devices (⌘N) opens your device library.

- **Add a JetKVM:** click +, and enter a name, its addresses and its password if it has one. Separate several addresses with commas, the preferred one first: a LAN IP address, a `.local` name, a Tailscale or other VPN name. Put `https://` in front of an address that uses it.
- **Connect:** click a device, or select it with the arrow keys and press Return. The most recently used one starts selected. Several devices open as tabs.
- **Change or remove one:** right-click it. Edit… changes it without connecting, its stored password too.

A device's screen lights up while it answers. The app asks its addresses over HTTP every 30 s while the window is visible, and every 5 s while a device doesn't answer. This never opens a session, which would end someone else's.

The **Setup** badge has a dot for each of firmware, password and Tailscale, filled when that is done, as of the last connection. A click on it connects and opens [Device Settings](#device-settings).

### Device Settings

Device › Device Settings… has everything about the current window's device. Changes apply at once; addresses when you press Return or leave the field.

- **General:** its name, its addresses, and whether stream quality adapts to the network.
- **Remote Computer:** its operating system, display mode and scroll direction. For a Mac behind the BlitzKVM firmware also [Clipboard Sync](#clipboard-sync) and [Approvals](#remote-approvals).
- **JetKVM:** [firmware, password and Tailscale](#set-up-the-jetkvm), what [AI agents](#ai-agents) may do, and with the BlitzKVM firmware **Browser Access**. Turned off, the JetKVM refuses web browsers, while BlitzKVM still connects and can turn it back on.

### Set up the JetKVM

Device Settings › JetKVM has one button for each of these:

- **Firmware:** Install… puts the [BlitzKVM firmware](#blitzkvm-firmware) on the JetKVM, and Update… a newer build of it. The menu next to the button reinstalls a build, switches to JetKVM's own firmware, or restarts the JetKVM. Both builds come with the app, so nothing is downloaded. The JetKVM restarts, which takes about a minute. The build before stays on it as a backup, and the JetKVM goes back to it by itself when the new one doesn't answer within a few minutes, so an install over Tailscale can't lock you out. The Firmware row says so if that happened.
- **Password:** Set Password…, so that not everyone who can reach the JetKVM controls the computer. It needs 8 to 72 characters and is kept in your keychain. The menu changes it or turns it off.
- **Tailscale:** Install… downloads the current release from Tailscale, checks it and starts it, without a restart. Your browser opens to log in. Once the JetKVM is on your tailnet, its name (for example `mac-mini-jetkvm.example.ts.net`) is added to the device's addresses. **Turn off key expiry** for it in Tailscale's admin console, or it drops off the tailnet when its key expires. Firmware from 0.5.12 on also has a Tailscale client of its own, off by default. While that one is on, the row shows it and doesn't install another. In the JetKVM's web interface, open Settings › Remote access › Tailscale on BlitzKVM firmware or Settings › Access › Tailscale on JetKVM's own 0.5.12 firmware.

Installing uses SSH: the app turns on the JetKVM's Developer Mode and adds its own key, keeping any others.

### Away from home

List the LAN address first and the tailnet name second. At home the LAN address answers first; away, the tailnet name does.

**An open window follows you** between the two, so you can close the lid at home and open it elsewhere. When the session drops, the window tries the addresses every 3 s and moves to the first that answers. Back home, it returns to the LAN address within about 15 s, once you pause for 2 s; the picture stops briefly. An address that answers but gives no session for 20 s goes last, until the network changes or for 30 minutes. The title bar shows the address in use.

**The status bar names the way the picture takes:** via LAN, via Tailscale, via Tailscale relay `<region>` (Tailscale found no direct path, which is much slower), via VPN, or via internet.

**Past the JetKVM's own Tailscale:** with Tailscale on the JetKVM, its processor encrypts every packet and limits the picture to [about 2 to 2.5 Mbit/s](../BENCHMARKS.md#over-tailscale-on-the-jetkvm). The app therefore looks for a direct path through both routers, or over the LAN when you are home. Picture and input then [skip Tailscale](../BENCHMARKS.md#a-direct-path-past-tailscale-on-the-jetkvm), still encrypted.

- Through routers it needs the BlitzKVM firmware (0.5.9-fork.9 or later); the LAN path works with JetKVM's own.
- Where no direct path works, the session stays on Tailscale, connects about 1.5 s later, and doesn't try again on that network for 30 minutes.
- It asks [public STUN servers](PRIVACY.md#servers) for both ends' internet addresses. Settings › General › Connect directly over the internet turns it off.

### Keyboard and pointer

- **Take the keyboard:** click the remote screen or press ⌘ twice. Every key then goes to the remote computer, system shortcuts such as ⌘Tab and this app's own menu shortcuts included.
- **Give it back:** press and release ⌃⌘. Leaving the window does it too.
- **Selecting the window alone doesn't take the keyboard**, so ⌘Tab passes through. If you type before that, the picture dims and says how to take control.
- **Pointer:** hovering over the picture moves the remote pointer there, also while another app is active. Scrolling needs the keyboard taken.
- **Your own pointer is hidden over the picture.** View › Local Pointer shows it as a dot or an arrow, which moves without the stream's delay and hides when it rests.
- **On a Mac, the JetKVM's display must be the main display** (System Settings › Displays), or the pointer never shows on it: macOS maps the JetKVM's pointer onto the main display only.
- **On a PC**, choose Device › Remote Is a PC: ⌘ and Control are then swapped, so ⌘C sends Ctrl+C.
- **Paste text as keystrokes:** Device › Paste Clipboard as Keystrokes (⌥⌘V) types this Mac's clipboard, for a login screen for example. The JetKVM's keyboard layout (its web interface › Settings › Keyboard and mouse) must match the remote computer's. Use the menu, or release the keyboard before you press the shortcut. Cancel Paste stops a long one.
- **A key seems stuck:** Device › Release All Keys.

**⌘Tab switches apps on this Mac?** Choose Device › Enable System Shortcut Capture… and allow BlitzKVM under Privacy & Security › Accessibility, then click the remote screen again. If BlitzKVM is already on there, macOS may have kept the permission of an earlier copy (0.5.3 changed the app's signature): remove the entry with −, add the app with + and turn it on. If the status bar says Secure Input is on, leave the password field on this Mac first.

### Shortcuts for this Mac

Settings › Shortcuts keeps key combinations on this Mac while a window has the keyboard, so another app's hotkey still works, a dictation app's ⌥ fn for example.

- **Record Shortcut** takes a key with modifiers, a function key, two or more modifiers alone, or fn. Shortcuts that another app sends count too, such as a mouse button's in Logi Options+.
- **Keep control:** the window takes the keyboard back when it is in front again within 10 minutes of the shortcut. A dictation app's window may take the focus while you speak.
- **Send what apps paste to the remote computer** (on by default): when another app pastes into the window, as dictation does, this Mac's clipboard is pasted on the remote computer. With [clipboard sync](#clipboard-sync) it arrives exactly; otherwise it is typed. A ⌘V you type yourself still pastes the remote's own clipboard.

### Power, disk images, serial

All in the Device menu:

- **Wake Computer** nudges the pointer and taps Shift, for a sleeping display, and sends JetKVM's wake signal, for a sleeping computer.
- **Power** presses the power or reset button (ATX) or switches DC power, with the matching extension on the JetKVM's port. Extension Port chooses which one is active.
- **Restart JetKVM** takes about a minute. The computer keeps running, and the window reconnects by itself.
- **Virtual Media** (⇧⌘M) gives the computer a disk image as a CD or a disk: from a URL, or uploaded to the JetKVM's storage. The JetKVM reads a URL as the computer needs it, so that server must support byte ranges. An interrupted upload resumes when you upload the same file again.
- **Serial Console** (⇧⌘L) talks to what is on the JetKVM's serial port.
- **Open JetKVM Web Interface** opens JetKVM's own settings in your browser.

## View modes

Choose one in the View menu or in the menu in the status bar. It is saved per device.

| Mode | Shows the remote screen | Good to know |
|---|---|---|
| Match Window (⌘5, the default) | The remote display takes the window's size | For computers whose only display is the JetKVM, see [below](#match-window) |
| Actual Size (⌘1) | As large as a monitor of that resolution would show it | The window sizes itself to it; a smaller window pans with the pointer |
| Scale to Fit Window (⌘2) | As large as the window allows | |
| Pixel for Pixel (⌘3) | One remote pixel per pixel of this Mac's screen | Tiny on Retina; for inspecting pixels |
| Largest Whole Multiple (⌘4) | The largest whole multiple that fits | Exact pixels, never smoothed |

View › Fit Window to Remote Screen (⌥⌘0) sizes the window to the picture, and Lock Aspect Ratio keeps its shape while you resize.

### Match Window

Resize the window or go full screen, and the remote computer switches its resolution to match. The picture pauses for 2 to 5 s while it detects the new display.

**Don't use it for a Mac that has another monitor.** macOS treats every size as a new display, so the JetKVM's is no longer the main one: it shows an empty desktop, and the pointer can't reach it.

- **The remote keeps the last size** after you quit. To undo it, open the JetKVM's web interface › Settings › Video and set EDID to JetKVM Default.
- **View › Match Window Scale:** 100% is one remote pixel per window point. 200% doubles everything, 50% gives twice the resolution.
- **View › Match Window Refresh:** Automatic takes the largest picture, then the highest rate that allows it. A window of up to about 1280×760 gets 120 Hz; a very large one may get as little as 24 Hz. Choose a fixed rate for a smoother, smaller picture: the menu shows the size each rate gives.
- **Limits:** at 60 Hz about 1920×1080, or 2448×1024 for a 21:9 window; at 40 Hz 3008×1268. The largest sizes need the BlitzKVM firmware, as JetKVM's own stops at 3.1 megapixels. A larger window gets the largest size of its shape, enlarged to fit.
- **A thin border in full screen** is normal: the remote's size goes in steps of 16 × 4 pixels.
- **When this Mac's screens sleep or change,** the remote keeps its size until the window has settled. Behind a closed lid without a monitor that takes up to 30 s.

### Full screen

Rest the pointer at the top edge to get the menu bar and the window's buttons, and with them the way out (also ⌃⌘F when the remote doesn't have the keyboard). The Dock stays hidden, because the bottom edge belongs to the remote. Settings › General › Connect in full screen opens every device that way.

## Picture

Text is enlarged by a small neural network trained on macOS text, up to 3×, and by AMD FSR 1 beyond that or on a graphics chip too slow for it. There is nothing to set up. To change it:

- **View › Exact Pixels at Whole-Number Scales** shows hard-edged pixels instead, where the scale is a whole number.
- **View › Scaling Filter** replaces the method with another one (FSR 1, Lanczos-3, bicubic, bilinear, nearest neighbor). Automatic is best for most.
- **View › Show Status Bar** (⌘/) hides the status line in every window.

**When the picture stops,** the last one stays, dimmed, under a note that says why and what happens next. Only the note's button takes clicks: **Wake Computer** when the computer sends no picture, **Reconnect** when someone else has taken over the JetKVM.

## Stream quality

View › Stream Quality is **Automatic** by default. When the link can't keep up, the picture loses sharpness, never frame rate. Automatic steps down within a fraction of a second, and up again one level at a time after 20 s without trouble (a minute with JetKVM's own firmware). A dot in the menu marks the level in use. On a LAN it stays at maximum unless frames queue up.

Choosing a level turns Automatic off for that device. With JetKVM's own firmware the level is a setting of the JetKVM, shared by everyone who connects, and each change interrupts the picture briefly.

With the BlitzKVM firmware a still screen turns near-lossless shortly after it stops changing, except at the lowest level. On slower links only the parts that changed are refreshed.

## Audio

The remote computer's sound plays on this Mac. View › Play Audio turns it off for all windows.

1. On the remote computer, choose the JetKVM as the sound output. A Mac lists it as "Playback Inactive" in System Settings › Sound › Output.
2. Play something. The status bar names the codec while sound plays.

- The BlitzKVM firmware sends stereo (Opus, about 128 kbit/s, nothing while it is silent). JetKVM's own firmware sends telephone quality.
- JetKVM firmware keeps sound off until a client turns it on. The first window that controls the computer does so and reconnects once, which takes about a second. View-only windows never turn it on.
- On a jittery link, sound starts a little later so that it doesn't break up.

## Clipboard sync

Copy on one Mac, paste on the other, both ways. It needs the BlitzKVM firmware (0.5.9-fork.8 or later) and a Mac on the other end.

**Set it up** (about a minute):

1. On the remote Mac, turn on Remote Login in System Settings › General › Sharing. Unlock it, and leave it alone until the setup is done: on a locked Mac the keystrokes would go to the password field.
2. Check that the remote Mac's input source matches the JetKVM's keyboard layout (its web interface › Settings › Keyboard and mouse).
3. Choose Device Settings › Remote Computer › Clipboard Sync › Set Up….

The JetKVM adds a USB network link to the remote Mac, whose keyboard, mouse and virtual media reconnect once. A MacBook may first ask whether to allow the accessory. BlitzKVM then opens Terminal there, types one command and closes the window. The command lets this Mac's key in, over that link only.

The setup can type in these layouts: Belgian, Czech, Danish, British and U.S. English, French, German, Italian, Norwegian, Polish, Portuguese, Slovenian, Spanish, Swedish, Swiss French and Swiss German. For three of them the Mac's input source has to be Spanish – ISO, Polish – Pro or Swedish – Pro. With another layout, such as Hungarian, Japanese or Russian, switch both sides to one of these for the setup.

**What syncs:** plain and rich text, HTML, links and images, up to 8 MB per copy (images are left out first). Not files, and nothing that a password manager marks as private. What was on either clipboard before stays where it is. View-only windows don't sync.

**Turn Off** stops it and keeps the key on the remote Mac. **Remove…** takes the key off and turns the USB link off. **Forget on This Mac…** is for a remote Mac you can't reach any more.

On macOS 15.4 and later, macOS may ask whether BlitzKVM may read the clipboard. Allow it, or set BlitzKVM to Always Allow in System Settings › Privacy & Security › Paste from Other Apps.

## Remote approvals

Prompts on the remote Mac come to you: on this Mac, where you approve with Touch ID or your password, and on your iPhone, where you approve with Face ID. Prompts that nobody answers time out and ask for the password as before.

It needs the BlitzKVM firmware (0.5.9-fork.10 or later; 0.5.9-fork.11 for the picture of the screen) and a Mac on the other end.

| Prompt | Your approval | Waits |
|---|---|---|
| `sudo`, also in an AI agent's terminal | is a signed decision that the remote Mac checks itself | 120 s |
| `blitzkvm-remote confirm "Deploy?"`, for scripts and agents that want a yes | the same | 120 s |
| 1Password's access prompts (its CLI and SSH agent) | clicks Authorize, or types the 1Password password if 1Password is locked | 60 s |
| macOS password dialogs | types the Mac's password | 120 s |
| The lock screen, when you ask to unlock | types the Mac's password | 120 s |

### Set up approvals

1. Set up [clipboard sync](#clipboard-sync) first. Approvals use its USB link and login.
2. For your iPhone, or for this Mac away from the JetKVM's network, you need a relay. Enter its URL in Settings › Approvals › Relay and click Save. It is a small Cloudflare Worker that you [deploy yourself](../relay/README.md#deploy). Without one, only Macs that reach the JetKVM directly get requests.
3. In Device Settings › Remote Computer › Approvals, choose **Turn On…**. This Mac becomes the owner.
4. In the same row, choose **Install on** (your computer)**…** and enter the remote Mac's password. This installs a small background service and a sudo plugin there. The service needs no Accessibility or Screen Recording permission.
5. For an iPhone, choose Settings › Approvals › **Pair iPhone…** and scan the code with the iPhone app. Compare the ID the iPhone shows with the one on this Mac, then click Add. Clear "Also an owner" if the iPhone shouldn't add and remove devices. A code works for 5 minutes and only while its sheet is open.
6. For an Apple Watch (watchOS 11 or later, with a passcode), pair its iPhone first. Then show a new code on the Mac, and on the iPhone choose Settings › Paired JetKVMs › **Add Apple Watch** and scan it. Open BlitzKVM on the Watch, compare the ID it shows with the one on this Mac, clear "Also an owner", then click Add.

**Install only on an account you trust.** The first install sends the password through that user's login, where anything already running as that user could read it ([why](../remote/README.md#threat-model)). Later updates (Reinstall on…) and the removal need no password, only Touch ID. If BlitzKVM 0.5.2 or older installed the service, the next Reinstall once more uses the password stored in Settings › Approvals, and the remote Mac's sudo asks you to approve it.

Also in the row's menu: **Keep 1Password Running** starts 1Password again in the background after it quits. Without it, `op` fails without a prompt when 1Password isn't running.

### Answer a request

Before you approve, check what asks, on which computer and through which programs. Unsigned programs are marked. For sudo and `confirm`, compare the two-digit code with the one in the remote terminal. For a prompt on the screen, look at the picture: the JetKVM takes it when the request comes in, also with no window open. Click it to enlarge.

- **One question at a time:** other requests wait below; click one to open it. A command longer than 8 lines must be shown in full before you can approve it.
- **Allow for 10 min** (sudo and `confirm`) lets the same user and program ask again from the same terminal without asking you. After any approved sudo, sudo itself stays approved for 5 minutes, as after a typed password.
- **While you look at the remote computer in full screen,** no panel covers it. A hint at the top of the picture has Details and, for prompts on that screen, Approve. The request moves to the panel when you look away.
- **On the iPhone** a request comes again every 20 s, every 10 s for 1Password, until someone answers; then a quiet note replaces it. Turn off Settings › Repeat Until Answered to make the repeats silent. You can deny from the notification; approving opens the app.
- **On the Apple Watch** requests come as notifications while the iPhone is locked, and show in the app. Approve or deny in either: the Watch has to be unlocked on your wrist, or asks for its passcode. This hasn't been tried on a real Watch yet. It can't approve requests that need a stored password: use the iPhone or the Mac for those. To have to scroll through a request before you can approve it, turn on Settings › Read to the End First on the Watch; its notifications then only offer Deny.
- **On the Apple Watch** requests come as notifications while the iPhone is locked, and show in the app. Approve or deny in either; the Watch has to be unlocked and on your wrist. It can't approve requests that need a stored password: use the iPhone or the Mac for those. To have to scroll through a request before you can approve it, turn on Settings › Read to the End First on the Watch; its notifications then only offer Deny.
- **Unlock a computer:** click Unlock… in Settings › Approvals, or Unlock on the JetKVM's page on the iPhone (Settings › Paired JetKVMs). If the computer is locked, a request comes up that names the device that asked. On the iPhone, the line under the computers then follows it until the computer is unlocked or the JetKVM says why not.
- **After you answer,** a request stays open until the JetKVM says how it ended: approving a prompt on the screen only starts the typing or the click. "Answer not confirmed" means that your answer was sent, but the JetKVM never reported back; check the remote computer.

### What an approval does

- **sudo and `confirm`:** your device signs the decision with a key in its Secure Enclave, and the remote Mac checks the signature. The JetKVM and the relay can't forge one.
- **Prompts on the screen:** the JetKVM clicks or types, only into the window that the remote Mac checked, and only for that request. Your own keyboard and pointer are blocked meanwhile.

### Passwords and devices

- **Stored passwords** stay on your devices, sealed behind Touch ID or Face ID. An approval hands one to the JetKVM for that request only, encrypted, and the JetKVM forgets it once typed. Set, replace or remove them in Settings › Approvals, or in Settings on the iPhone.
- **Owners** add and remove devices (Revoke…). A revoked device can't approve anything once the remote Mac has heard of it. If the JetKVM was offline, Settings says so, and the change goes out when BlitzKVM reaches it.
- **After a Face ID change** the iPhone's keys stop working. Choose Settings › Reset Keys… there and pair it again.
- **Turning approvals off** or removing the computer also removes its stored passwords from this Mac. To take the service off the remote Mac, choose Remove from… before you turn approvals off.

What the relay learns is in [Privacy and security](PRIVACY.md#remote-approvals).

## AI agents

Claude Code, Codex and other agents can see and operate the computers behind your JetKVMs, through one MCP server for all of them. It needs firmware 0.5.12 or later, JetKVM's own or BlitzKVM's.

**Set it up:** in Settings › Agents, name the connection, choose its role and JetKVMs, and click Create & Copy Prompt. Paste the prompt to your agent, which adds the server to its own configuration. The prompt holds no secret. It comes in two forms: for any MCP client and for mcporter.

| Role | Allows |
|---|---|
| View | Seeing the screen |
| Control | Also keyboard, mouse, power and disk images, the serial console with its extension, and a terminal where JetKVM's OS Services runs on the computer |
| Admin | Also changing the JetKVM's settings, and a root shell on it |

- **Several computers:** a connection covers all JetKVMs, those you add later too, or only those you select. Each can have a role of its own. With more than one, agents name the computer in every call.
- **Give a sensitive computer a connection of its own.** An agent's "always allow" counts for every JetKVM of a connection.
- **Waiting:** BlitzKVM sets up a JetKVM when you next connect to it. Finish Now… does it at once, which ends someone else's session there.
- **Taking rights away** works at once, also for a JetKVM that is off. After you lower a role, the agent is back once the JetKVM has been set up again.

**While an agent works,** the window shows its name and last action. A key or click of yours interrupts it for 5 seconds. **Take Control** (also in the Device menu) stops agents' keyboard and mouse until you click Resume or your session ends. They still see the screen and can use power and disk images. To stop everything, turn off Device Settings › JetKVM › Allow agent and API access, or take the JetKVM away from the connection.

**How agents reach the JetKVM:** over Tailscale first, then https, then the local address. Over plain http in the local network the JetKVM must first prove that it is yours, which needs the BlitzKVM firmware (0.5.12-fork.5 or later). With other firmware, use Tailscale or https.

**When a connection breaks** in the middle of a click or typing, it isn't repeated: the agent hears that it may have been carried out. Cancelling stops typing at once with BlitzKVM firmware 0.5.12-fork.5 or later; older firmware types to the end.

Rights keep an agent from doing the wrong thing by mistake. They are no wall against malicious software in your macOS account, which could use any of your connections.

## On the iPhone

The iPhone app (iOS 18 or later) shows and controls the same computers and answers [approvals](#remote-approvals). It isn't released yet: [build it with Xcode](../ios/README.md#build-and-sign).

- **Add a computer:** right-click a device in the Mac's Devices window, choose **Add to iPhone…** and scan the code. It brings all addresses but no password. Or pick a JetKVM found nearby (firmware 0.5.11 or later), or enter an address.
- **Pointer, upright:** tap the picture where you mean, or use the trackpad below it. **Sideways,** the picture itself is the trackpad; More › Touch in Full Screen changes that.
- **Gestures:** tap to click, hold for a right click, hold and slide to drag. Two fingers scroll or, tapped, right-click. Pinch zooms. Three fingers swiped open Mission Control and switch Spaces, or Task View and desktops on a PC.
- **Keyboard:** iOS's keyboard, with Escape, Tab, modifiers and arrows above it and more keys behind fn. Tap a modifier to hold it for the next key, twice to keep it. It types with the computer's layout; change that in More › Keyboard Layout, which sets it on the JetKVM for everyone. Where there is room, such as sideways, you get the computer's own keyboard.
- **Write first, then send:** the pencil opens a line with autocorrection and dictation. **Type** sends it, **Type ⏎** presses Return too.
- **iPhone Duo:** half-folded, the screen stands above the hinge, and the computer's keyboard and a trackpad with two buttons lie below it.
- **More › Display Size** gives the computer a display that is readable on the phone. The original comes back when you disconnect, or at the next connection if the iPhone lost it before. As with [Match Window](#match-window), don't use it for a Mac that has another monitor.
- **More** also has Type Clipboard, Wake, Power (ATX), Picture Quality, Sound (off at first) and BIOS Pointer, for a BIOS that ignores the normal one.
- **One session per JetKVM:** connecting ends another one. In the background the session goes on for about 20 seconds; after 10 minutes away the app asks before it connects again.
- **Privacy:** Settings can ask for Face ID before each connection, and stop keeping the last picture of each screen.
- **Licenses** of the app and the software in it are under Settings › About.

Firmware, agents, virtual media, the serial console and clipboard sync stay on the Mac.

## BlitzKVM firmware

JetKVM's open-source firmware with changes for desktop use. The app works with JetKVM's own firmware too; the BlitzKVM firmware adds:

- **Sharper text,** near-lossless still screens, and far less data while nothing moves ([measurements](../BENCHMARKS.md#picture-quality)).
- **Lower latency,** and smoother streaming on slow links.
- **Larger Match Window sizes,** up to 4.19 megapixels.
- **Stereo sound** that sends nothing while the computer is silent.
- **The direct path** past the JetKVM's own Tailscale.
- **[Clipboard sync](#clipboard-sync)** and **[remote approvals](#remote-approvals)**. Their USB link is off until you set it up. The computer sees it as one more network card, without internet: when you install an operating system there, pick the real card.
- **For scripts and AI agents:** among others, typing in another keyboard layout, and pressing a key again and again to reach the BIOS ([API.md](https://github.com/wottpal/kvm/blob/dev/API.md#set-up-a-computer)).
- **Hardening,** and the switch that turns off browser access.

**Install it, or go back to JetKVM's own,** in [Device Settings › JetKVM](#set-up-the-jetkvm). Installing any firmware other than JetKVM's own is at your own risk.

**Updates:** it doesn't update itself; new builds come with new versions of BlitzKVM. A version such as 0.5.12-fork.5 is the fifth BlitzKVM build on JetKVM's 0.5.12. Two things replace it with JetKVM's own: installing an update from the JetKVM's web interface, and JetKVM's automatic updates on a BlitzKVM build older than 0.5.10-fork.1.

The source is [wottpal/kvm](https://github.com/wottpal/kvm) (GPL-2.0). Its [`FORK.md`](https://github.com/wottpal/kvm/blob/dev/FORK.md) lists every change, with reasons and measurements.

## Troubleshooting

- **⌘Tab and other system shortcuts stay on this Mac:** see [Keyboard and pointer](#keyboard-and-pointer).
- **The remote pointer never shows, or the desktop is empty:** the JetKVM's display isn't the Mac's main display. Change that in its System Settings › Displays, and don't use [Match Window](#match-window) there.
- **"… is in use elsewhere":** a JetKVM has one session at a time, and someone else connected. Reconnect takes it back.
- **Keyboard and pointer stop while the picture stays live, then work again:** packets were lost on the way. The BlitzKVM firmware keeps the gap to about a second. The log records it as `input data channels stalled` and `… recovered`.
- **`<` and `^` (or `` ` `` and `§`) come out swapped:** check Device Settings › Remote Computer › Operating system. On a remote Mac that was told the JetKVM is an ISO keyboard, set it back to ANSI with System Settings › Keyboard › Change Keyboard Type….
- **No sound:** the remote computer plays to another output. Choose the JetKVM there, and check View › Play Audio. See [Audio](#audio).
- **"This JetKVM has no password and doesn't answer to this name":** without a password, newer firmware (after 0.5.12, and BlitzKVM's from 0.5.12-fork.1 on) answers only to its IP address and its own names, so that no website can reach it through your browser. Use the IP address, set a password, or add the name in the JetKVM's web interface (Settings › Password and HTTPS).
- **A device that uses https shows Offline although it is up:** its certificate may have changed. Connect to see the certificate alert, and trust the new one only if you changed it yourself.
- **The log** is `~/Library/Logs/BlitzKVM/app.log`. It holds your devices' names and addresses, so read it before you share it.
