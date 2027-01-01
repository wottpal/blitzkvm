# Security

BlitzKVM controls computers: a flaw in it can hand someone a keyboard and a screen. Please report security issues privately.

## Reporting

Use GitHub's private vulnerability reporting: **Security › Report a vulnerability** on [wottpal/blitzkvm](https://github.com/wottpal/blitzkvm/security/advisories/new). Include the version (BlitzKVM › About BlitzKVM), the JetKVM firmware (JetKVM's own or the BlitzKVM build, with its release), and steps to reproduce. Please don't open a public issue for it.

Issues in the BlitzKVM firmware go to [wottpal/kvm](https://github.com/wottpal/kvm/security/advisories/new); issues in JetKVM's own firmware go to [JetKVM](https://github.com/jetkvm/kvm/security).

## Scope

In scope: the Mac app and its helper (`blitzkvm-engine`), the iPhone app (`ios/`), the BlitzKVM firmware changes, and remote approvals: the protocol (`approval/`), the relay (`relay/`) and what is installed on the remote Mac (`remote/`). For example:

- input reaching a device whose identity was not confirmed;
- a password or session cookie sent to a host other than the pinned device, or over a changed certificate;
- Device Settings installing a firmware build that doesn't match its pinned SHA-256, or a Tailscale download that doesn't match the one Tailscale publishes;
- the updater installing an update that isn't signed with BlitzKVM's update key, or that comes from somewhere other than the release feed;
- the helper or app executing data received from a device;
- an AI agent's connection doing more than its role, or its token reaching a host that isn't the JetKVM;
- an approval taking effect without a valid signature from a current approver's presence key (sudo, `blitzkvm-remote confirm`), or a password typed outside the approved request (another window, twice, or without daemon-checked evidence);
- the relay, the JetKVM or anyone on the network reading a password or a request's details, or adding an approver without an owner's signature.

How the app protects sessions is described in [Privacy and security](docs/PRIVACY.md) and, for contributors, in the README's [Architecture](README.md#architecture).

A known limit of sessions, not a vulnerability by itself: **over plain http** the app can't tell your JetKVM from a host that poses as one at its address until it has logged in, so such a host can get the password. HTTPS with the pinned certificate, or Tailscale, prevents that.

Known limits of remote approvals, not vulnerabilities by themselves (reports that go past them are welcome):

- **Root on the remote Mac** can fake everything the daemon reports there.
- **Installing on the remote Mac** the first time sends its password through the user's own SSH login ([threat model](remote/README.md#threat-model)): a process already running as that user can read it, or swap the target key. Updates and removal go through the installed daemon on an owner's signed order instead, without the password; an order that runs anything but the files the owner signed is in scope.
- **Macs without a Secure Enclave** (virtual machines) keep the approver keys in the login keychain; Touch ID then guards them only in the app.
- **The relay** can delay or drop boxes and pushes, and sees who talks to which JetKVM and when. Any broker key may use a relay unless its `BROKERS` list names the brokers; a broker reaches only the phones that registered with it.

## Supported versions

Fixes go into the latest release; there are no maintained older branches.
