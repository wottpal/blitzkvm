/// The MCP tools of the BlitzKVM firmware this app ships (its tools/list for
/// an Admin token), each with the role it needs. The bridge offers these, so
/// an agent's tools stay the same whichever JetKVMs are reachable; what a
/// JetKVM lacks, the bridge says when it is asked for (AgentTools.problem).
/// The same as pkg/emulator/mcp_tools.json (testCatalogIsTheEmulators).
let agentToolCatalogJSON = #"""
[
 {
  "role": "view",
  "description": "Take a screenshot of the connected computer. Coordinates for all other tools are pixels in this image.",
  "inputSchema": {
   "properties": {},
   "type": "object"
  },
  "name": "screenshot"
 },
 {
  "role": "view",
  "description": "Get a region of the screen in more detail, to read small text. x and y are the top left corner of the region. A smaller region gives more detail.",
  "inputSchema": {
   "properties": {
    "height": {
     "description": "Height of the region in screenshot pixels.",
     "type": "integer"
    },
    "width": {
     "description": "Width of the region in screenshot pixels.",
     "type": "integer"
    },
    "x": {
     "description": "X in screenshot pixels.",
     "type": "integer"
    },
    "y": {
     "description": "Y in screenshot pixels.",
     "type": "integer"
    }
   },
   "required": [
    "x",
    "y",
    "width",
    "height"
   ],
   "type": "object"
  },
  "name": "zoom"
 },
 {
  "role": "control",
  "description": "Click at a point. Returns a new screenshot.",
  "inputSchema": {
   "properties": {
    "button": {
     "description": "Mouse button. Default: left.",
     "enum": [
      "left",
      "right",
      "middle"
     ],
     "type": "string"
    },
    "count": {
     "description": "Number of clicks: 2 for a double click. Default: 1.",
     "type": "integer"
    },
    "x": {
     "description": "X in screenshot pixels.",
     "type": "integer"
    },
    "y": {
     "description": "Y in screenshot pixels.",
     "type": "integer"
    }
   },
   "required": [
    "x",
    "y"
   ],
   "type": "object"
  },
  "name": "click"
 },
 {
  "role": "control",
  "description": "Move the pointer to a point without a click, for example to show a tooltip. Returns a new screenshot.",
  "inputSchema": {
   "properties": {
    "x": {
     "description": "X in screenshot pixels.",
     "type": "integer"
    },
    "y": {
     "description": "Y in screenshot pixels.",
     "type": "integer"
    }
   },
   "required": [
    "x",
    "y"
   ],
   "type": "object"
  },
  "name": "move_mouse"
 },
 {
  "role": "control",
  "description": "Press the left button at one point, move to a second point, and release. Returns a new screenshot.",
  "inputSchema": {
   "properties": {
    "from_x": {
     "description": "Start X in screenshot pixels.",
     "type": "integer"
    },
    "from_y": {
     "description": "Start Y in screenshot pixels.",
     "type": "integer"
    },
    "to_x": {
     "description": "End X in screenshot pixels.",
     "type": "integer"
    },
    "to_y": {
     "description": "End Y in screenshot pixels.",
     "type": "integer"
    }
   },
   "required": [
    "from_x",
    "from_y",
    "to_x",
    "to_y"
   ],
   "type": "object"
  },
  "name": "drag"
 },
 {
  "role": "control",
  "description": "Turn the mouse wheel with the pointer at a point. Returns a new screenshot. A computer with natural scrolling, which is the default on macOS, moves the content the opposite way. If the content moved the wrong way or did not move, use the opposite direction.",
  "inputSchema": {
   "properties": {
    "amount": {
     "description": "Wheel steps. Default: 3.",
     "type": "integer"
    },
    "direction": {
     "description": "Scroll direction.",
     "enum": [
      "up",
      "down",
      "left",
      "right"
     ],
     "type": "string"
    },
    "x": {
     "description": "X in screenshot pixels.",
     "type": "integer"
    },
    "y": {
     "description": "Y in screenshot pixels.",
     "type": "integer"
    }
   },
   "required": [
    "x",
    "y",
    "direction"
   ],
   "type": "object"
  },
  "name": "scroll"
 },
 {
  "role": "control",
  "description": "Type text on the keyboard at the current focus, 2000 characters at most. A window that just opened does not always have the focus: click it first. Use a newline for Enter. For shortcuts and special keys, use press_key. A program with autocorrect can change the typed text; paste_text puts in exact text. Returns a new screenshot.",
  "inputSchema": {
   "properties": {
    "layout": {
     "description": "Keyboard layout that the computer uses now, for this call only, for example en-US or de-DE. Default: the layout in the JetKVM settings. A BIOS, a boot menu and an installer often use en-US.",
     "type": "string"
    },
    "system": {
     "description": "System whose version of the layout to use, for this call only. Default: the system that OS Services reports, or the one in the JetKVM settings.",
     "enum": [
      "windows",
      "linux",
      "macos"
     ],
     "type": "string"
    },
    "text": {
     "description": "The text to type.",
     "type": "string"
    }
   },
   "required": [
    "text"
   ],
   "type": "object"
  },
  "name": "type_text"
 },
 {
  "role": "control",
  "description": "Paste text at the current focus through the clipboard: exact, fast, and independent of the keyboard layout. Needs OS Services on the connected computer; without it, the call returns an error and you use type_text. Replaces the clipboard content. Returns a new screenshot.",
  "inputSchema": {
   "properties": {
    "text": {
     "description": "The text to paste.",
     "type": "string"
    }
   },
   "required": [
    "text"
   ],
   "type": "object"
  },
  "name": "paste_text"
 },
 {
  "role": "control",
  "description": "Get the clipboard text of the connected computer as exact characters. First select the text and press the copy shortcut with press_key (ctrl+c, on macOS meta+c). Needs OS Services on the connected computer; without it, the call returns an error and you read the text from a screenshot.",
  "inputSchema": {
   "properties": {},
   "type": "object"
  },
  "name": "copy_text"
 },
 {
  "role": "control",
  "description": "Press one key or one key combination, for example enter, esc, tab, f5, ctrl+c, alt+f4, ctrl+alt+delete, cmd+space. To open a BIOS or a boot menu, restart the computer, then press its key with seconds. Returns a new screenshot.",
  "inputSchema": {
   "properties": {
    "keys": {
     "description": "Key names joined with +. Modifiers: ctrl, shift, alt, altgr, meta. cmd and win are other names for meta.",
     "type": "string"
    },
    "repeat": {
     "description": "Number of presses. Default: 1.",
     "type": "integer"
    },
    "seconds": {
     "description": "Press again and again for this many seconds, about 5 times a second, 30 at most. Use it instead of repeat.",
     "type": "integer"
    }
   },
   "required": [
    "keys"
   ],
   "type": "object"
  },
  "name": "press_key"
 },
 {
  "role": "control",
  "description": "Use the power controls of the connected computer, or read the power state. The button actions need the ATX Power Control extension of the JetKVM. The dc_on and dc_off actions need the DC Power Control extension. Only one extension is active at a time; state tells you which one. The actions that change the power return a new screenshot. state returns text only.",
  "inputSchema": {
   "properties": {
    "action": {
     "description": "press_power: short press of the power button. hold_power: 5 second press, forces power off. press_reset: reset button. dc_on: switch the DC power output on. dc_off: switch the DC power output off. wake: wake from sleep through USB. state: the active extension, and with ATX the power LED and disk LED, with DC on or off, voltage, current, and power.",
     "enum": [
      "press_power",
      "hold_power",
      "press_reset",
      "dc_on",
      "dc_off",
      "wake",
      "state"
     ],
     "type": "string"
    }
   },
   "required": [
    "action"
   ],
   "type": "object"
  },
  "name": "power"
 },
 {
  "role": "control",
  "description": "Connect a disk image from an HTTP URL to the computer as a virtual USB drive.",
  "inputSchema": {
   "properties": {
    "mode": {
     "description": "cdrom for an ISO image, disk for a raw disk image. Default: cdrom.",
     "enum": [
      "cdrom",
      "disk"
     ],
     "type": "string"
    },
    "url": {
     "description": "HTTP or HTTPS URL of an ISO or disk image.",
     "type": "string"
    }
   },
   "required": [
    "url"
   ],
   "type": "object"
  },
  "name": "mount_image"
 },
 {
  "role": "control",
  "description": "Remove the virtual USB drive from the computer.",
  "inputSchema": {
   "properties": {},
   "type": "object"
  },
  "name": "unmount_image"
 },
 {
  "role": "control",
  "description": "Run commands in a shell on the connected computer, as text, without the screen. Needs OS Services on the connected computer, with the terminal turned on; without it, the call returns an error and you use the screenshot, type_text and press_key tools. The call sends the input, then returns the output that arrives until the output stops for a moment, 5 seconds at most. Call without input to read more output of a long command. The session stays open between calls, and closes after 10 minutes without a call.",
  "inputSchema": {
   "properties": {
    "input": {
     "description": "Text to send. Write \\n for Enter. Control characters work, for example \\u0003 for ctrl+c. Leave it out to read new output only.",
     "type": "string"
    }
   },
   "type": "object"
  },
  "name": "terminal"
 },
 {
  "role": "control",
  "description": "Send text to the serial port of the JetKVM and read what the device on that port sends, for example the serial console of a server or a switch. Needs the Serial Console extension of the JetKVM as the active extension; the power tool with the action state tells you which extension is active. The text goes to the port as you write it, so write \\r if the device wants a carriage return. The call sends the input, then returns the output that arrives until the output stops for a moment, 5 seconds at most. Call without input to read more output of a long command. The session stays open between calls, and closes after 10 minutes without a call.",
  "inputSchema": {
   "properties": {
    "input": {
     "description": "Text to send. Write \\n for Enter. Control characters work, for example \\u0003 for ctrl+c. Leave it out to read new output only.",
     "type": "string"
    }
   },
   "type": "object"
  },
  "name": "serial"
 },
 {
  "role": "admin",
  "description": "List the JSON-RPC methods of the JetKVM that call_method can use, with their parameter names.",
  "inputSchema": {
   "properties": {},
   "type": "object"
  },
  "name": "list_methods"
 },
 {
  "role": "admin",
  "description": "Call a JSON-RPC method of the JetKVM, to read or change its settings.",
  "inputSchema": {
   "properties": {
    "method": {
     "description": "Method name from list_methods.",
     "type": "string"
    },
    "params": {
     "description": "Parameters by name.",
     "type": "object"
    }
   },
   "required": [
    "method"
   ],
   "type": "object"
  },
  "name": "call_method"
 },
 {
  "role": "admin",
  "description": "Run commands in a root shell on the JetKVM itself, not on the connected computer. Use it to examine or repair the JetKVM. For the connected computer, use terminal. The call sends the input, then returns the output that arrives until the output stops for a moment, 5 seconds at most. Call without input to read more output of a long command. The session stays open between calls, and closes after 10 minutes without a call.",
  "inputSchema": {
   "properties": {
    "input": {
     "description": "Text to send. Write \\n for Enter. Control characters work, for example \\u0003 for ctrl+c. Leave it out to read new output only.",
     "type": "string"
    }
   },
   "type": "object"
  },
  "name": "shell"
 }
]
"""#
