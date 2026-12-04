# Mise and Guided Project Setup Overview

- Authoritative specification: [spec.md](spec.md)

Think of mise as Dev Manager's tool cupboard. **Development Setup** puts mise there once with your approval; it doesn't stock the tools for any particular project.

Add a package folder and Dev Manager might suggest its `dev` script and explain that the workspace pins a particular pnpm version. Approve **Set up requirements** to put the missing versions in the cupboard. Another project can reuse those versions or use different ones without switching your Terminal defaults.

**Install dependencies** is a separate choice. **Run** uses the project's prepared tools from the folder you selected. If you prefer a **Custom** command, it still runs in your existing shell environment rather than using the cupboard.
