# Mise and Guided Project Setup Overview

- Authoritative specification: [spec.md](spec.md)

Think of mise as Dev Manager's tool cupboard. **Development Setup** puts mise there once with your approval; it doesn't stock the tools for any particular project.

Add a package folder and Dev Manager might suggest its `dev` script and explain that the workspace pins a particular pnpm version. The preview uses cached inventory. **Add & Set Up** saves a Guided project and checks its requirements; only a separate **Install** click puts the displayed missing versions in the cupboard. If the tools are already verified, the project is Ready. Another project can reuse those versions or use different ones without switching your Terminal defaults.

**Install dependencies** is a separate choice. **Run** uses the project's prepared tools from the folder you selected. Only Node projects with a supported manager and a usable declared script can be added; otherwise the app explains why. Add and Settings show one primary script and its versions, with no command fallback.

Existing Guided script and version choices are retained. An older registration without a selected script stays inactive: remove it from the app and add the folder again if it is supported. This does not delete or change your checkout or tools.
