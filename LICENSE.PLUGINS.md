# Additional permission for plug-ins

Indium Download Manager is free software: you can redistribute it and/or modify it under the terms of the
GNU General Public License version 3 (see `LICENSE`).

A "plug-in" here is a program, script, WebAssembly module, Linux program or web page that is not part of
Indium Download Manager and that Indium loads or runs through its plug-in interfaces: the `plugin.json`
format, the `indium` JavaScript and WebAssembly interfaces, the Linux environment, and the compatibility
interfaces for Gopeed extensions and userscripts.

As an additional permission under section 7 of the GNU GPL version 3, the copyright holders of Indium Download
Manager give you permission to combine Indium with plug-ins, to run the result, and to distribute or offer
plug-ins for it (also in a plug-in directory of your own), whatever the licence of the plug-in, including
licences that do not provide its source code. A plug-in does not have to be under the GNU GPL because it uses
these interfaces.

This permission does not:

- change the terms of Indium itself, or of a modified Indium: those stay under the GNU GPL;
- cover code copied from Indium into a plug-in, other than what using the interfaces requires and the
  examples in the plug-in documentation, which you may use in a plug-in under any terms;
- oblige any plug-in directory to accept a plug-in. Each directory sets its own rules.

If you change Indium Download Manager, you may extend this permission to your version, but you do not have to.
If you do not, delete this file from your version.

This permission covers only code whose copyright holders have granted it. Parts of the app under other licences
(listed in `App/Licenses`) keep their own terms. A plug-in for the Linux environment is a separate program that
the emulator (the ish-arm64 fork, GNU GPL version 3) runs; it is not combined with the emulator.
