# Herdway

**Encuentra la sesión que modificó un archivo. Consulta cuánta cuota queda. Retoma el trabajo en otro agente.**

Herdway es una aplicación nativa de macOS para **Claude Code, Codex, Antigravity, Cursor, OpenCode y Copilot CLI**. Lee los registros que tus herramientas ya guardan en tu Mac. Puedes buscar entre proyectos, revisar cambios sin terminar y diagnosticar problemas de configuración sin crear una cuenta de Herdway.

[![CI](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml)
[![Última versión](https://img.shields.io/github/v/release/Kilbex/Herdway?label=Download&color=167963)](https://github.com/Kilbex/Herdway/releases/latest)
[![Licencia MIT](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14.5 o posterior](https://img.shields.io/badge/macOS-14.5%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · Español · [Français](README.fr.md) · [Deutsch](README.de.md)

[Descargar](#descargar) · [Compilar en tu Mac](#compilar-en-tu-mac) · [Probar un relevo](#probar-un-relevo) · [Explorar la aplicación](#explorar-la-aplicación) · [Privacidad](#privacidad-y-permisos) · [Herramientas de línea de comandos](#herramientas-de-línea-de-comandos)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
  <img src="docs/assets/overview-light.png" alt="Vista general de Herdway mostrando sesiones de programación recientes, cuota restante y un problema de configuración" width="100%">
</picture>

*Vista general con datos sintéticos. En este ejemplo, a Claude Code le queda un 12% en una ventana mientras que a Codex aún le queda un 59% de su cuota semanal.*

## Probar un relevo

Supón que Claude Code alcanza un límite a mitad de una corrección. La siguiente persona o agente necesita saber qué archivos cambiaron y qué pruebas siguen pendientes.

1. Abre **Sesiones (Sessions)** y selecciona **Finalizada por límite (Ended on a limit)**. Elige la conversación y revisa su última respuesta, las ediciones registradas y el estado actual de Git.
2. En **Proyectos → Memoria y notas (Projects → Memory & notes)**, revisa **Qué recibe el siguiente agente… (What the next agent gets…)** para esa carpeta. Activa las notas de trabajo y conecta el agente receptor si hace falta.
3. Desde la sesión finalizada, elige **Continuar en Codex (Continue in Codex)**. Revisa el prompt propuesto, añade las comprobaciones pendientes y elige **Copiar (Copy)** o **Abrir en Terminal (Open in Terminal)**.
4. Cuando eliges Terminal, la nueva sesión se inicia en la misma carpeta. Pide al agente que contraste la nota con el árbol de trabajo actual antes de editar.

Continuar está disponible para las sesiones compatibles cuando tienes instalado un cliente de Claude Code, Codex o Antigravity. Para seguir en la conversación original, usa **Reanudar en Terminal (Resume in Terminal)** cuando esté disponible.

## Descargar

Descarga directamente la imagen de disco universal para macOS (**Apple silicon e Intel**, **macOS 14.5 o posterior**) desde [GitHub Releases](https://github.com/Kilbex/Herdway/releases/latest):

1. Descarga **`Herdway-2.3.0.dmg`** y **`SHA256SUMS.txt`** desde la [última versión](https://github.com/Kilbex/Herdway/releases/latest) y verifica opcionalmente la suma de comprobación:

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. Abre el DMG y arrastra **Herdway** a **Applications**.
3. Expulsa la imagen de disco y abre **Herdway** desde **Applications**.

**Primer inicio (firma ad-hoc, sin notarización de Apple):** La suma SHA-256 verifica la integridad de los bytes descargados, no la notarización de Apple. Si macOS bloquea la app al abrirla por primera vez, pulsa **Listo (Done)**, abre **Ajustes del Sistema → Privacidad y seguridad (System Settings → Privacy & Security)**, desplázate hasta **Seguridad (Security)** y haz clic en **Abrir de todos modos (Open Anyway)** (en macOS 15 Sequoia y posteriores, `Control-click → Abrir` ya no omite Gatekeeper). Como alternativa, elimina el atributo de cuarentena desde Terminal tras instalarla:

```sh
xattr -dr com.apple.quarantine /Applications/Herdway.app
```

Dado que la firma ad-hoc cambia en cada compilación, macOS puede volver a solicitar permiso para Escritorio, Documentos y Descargas tras una actualización; para conservar esos permisos entre compilaciones, compila y firma localmente como se indica abajo. Las versiones publicadas en GitHub Releases no incluyen feed de actualización integrado: usa **Watch → Custom → Releases** para recibir avisos de nuevas versiones.

## Compilar en tu Mac

Herdway funciona en **macOS 14.5 o posterior**. Para compilar desde el código fuente, necesitas **Xcode 27.1**, Git y Python 3.11 o posterior accesible como `python3`. El proyecto de Xcode está incluido en el repositorio.

Si el compilador de Swift falla al compilar el destino arm64 Release en Xcode 26.6, cambia a Xcode 27.1. Ejecuta `xcodebuild -version` para comprobar qué versión usa tu terminal.

En un directorio donde quieras guardar el código fuente, clona los cuatro repositorios **uno junto al otro**. Xcode resuelve las otras tres bibliotecas mediante rutas relativas.

```sh
git clone https://github.com/Kilbex/Herdway.git
git clone https://github.com/Kilbex/MemoPier.git
git clone https://github.com/Kilbex/MCPTare.git
git clone https://github.com/Kilbex/QuotaPier.git

cd Herdway
python3 -B ../MemoPier/tools/prepare-build.py
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -configuration Release -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- build
open build/DerivedData/Build/Products/Release/Herdway.app
```

Esto crea una aplicación con firma ad-hoc dentro del directorio de trabajo. Puedes probarla sin instalar nada en `/Applications`. La pantalla de bienvenida explica el acceso local antes del primer análisis.

<details>
<summary>Instalar, firmar o empaquetar tu propia compilación</summary>

- Ejecuta `tools/install.sh --restart` para compilar, instalar en `/Applications` y volver a abrir Herdway. El instalador puede reemplazar una copia existente.
- Ejecuta `tools/signing.sh` para inspeccionar las identidades disponibles. Si tienes un certificado local de desarrollo, `tools/signing.sh pin` guarda tu elección en el archivo ignorado `Config/Signing.local.xcconfig`. Una identidad estable ayuda a macOS a recordar los permisos de carpetas entre compilaciones.
- Ejecuta `python3 -B tools/memory_release.py check` para comparar MemoPier con las [entradas fijadas](Config/MemoPier.lock.json). Si difieren, cambia a la revisión de MemoPier registrada antes de empaquetar.
- `tools/make_dmg.sh` crea una imagen de disco en `dist/`. Las compilaciones locales ad-hoc no cuentan con notarización de Apple.

</details>

## Explorar la aplicación

Pulsa **⌘K** para saltar a una sesión, proyecto, habilidad o comando. Pulsa **⌘?** para abrir la guía integrada.

| Vista | Atajo | Una primera comprobación útil |
| --- | --- | --- |
| Resumen (Overview) | `⌘1` | Abre **Cuotas (Quotas)** para ver horas de reinicio y frescura de los datos, o **Uso (Usage)** para totales diarios y estimaciones según tarifas de API. |
| Diagnóstico (Doctor) | `⌘2` | Detecta un ejecutable faltante, un hook lento o una habilidad que un agente no ve. Inspecciona el cambio propuesto antes de aplicarlo. |
| Proyectos (Projects) | `⌘3` | Compara el contexto de inicio registrado por cada agente con estimaciones de instrucciones, habilidades y herramientas MCP. |
| Sesiones (Sessions) | `⌘4` | Escribe para filtrar por título o proyecto. Pulsa Retorno para buscar en el texto de la conversación. Filtra por **Ediciones sin confirmar (Edits uncommitted)** para retomar trabajo inacabado. |
| Ejecución en vivo (Live Runtime) | `⌘5` | Encuentra un agente en ejecución que espera entrada o un proceso MCP que quedó abierto tras cerrarse su agente. |
| Inventario (Inventory) | `⌘6` | Rastrea una habilidad, regla, hook, plugin o servidor MCP hasta el archivo que lo configuró. |
| Agentes (Agents) | `⌘7` | Compara las versiones instaladas y los ajustes configurados con los valores registrados en las sesiones. |

<details>
<summary>Ver Sesiones y Diagnóstico con proyectos de ejemplo</summary>

**Sesiones (Sessions)** reúne conversaciones de todos los agentes. Los filtros inferiores separan límites, errores y cambios de archivos pendientes.

![Historial de sesiones entre seis agentes, con filtros para errores, límites y ediciones sin confirmar](docs/assets/sessions-dark.png)

**Diagnóstico (Doctor)** señala problemas concretos de configuración. Aquí, un comando de servidor ausente y hooks lentos afectan al mismo proyecto.

![Diagnóstico mostrando una advertencia de presupuesto de habilidades, un comando MCP ausente y tiempos de hooks](docs/assets/doctor-light.png)

</details>

La cobertura varía según el agente y la versión. Por ejemplo, el historial de Cursor en escritorio admite búsqueda de conversaciones, pero carece de lecturas de cuota y comandos para reanudar en Terminal. Git informa del estado actual del archivo, que puede incluir cambios posteriores a la sesión. Las lecturas parciales se etiquetan explícitamente y `≈` marca las estimaciones.

## Privacidad y permisos

- **En tu Mac.** Herdway guarda su índice, las notas de trabajo, la memoria del proyecto opcional y las copias de seguridad de edición en local. No tiene telemetría ni analítica. Revisa las notas antes de compartirlas con un agente de programación que pueda enviar contexto a su proveedor.
- **Cambios en archivos.** Las ediciones de configuración compatibles muestran un diff, guardan una copia local y comprueban si hubo modificaciones intermedias. Usa **⌘Z** para las ediciones compatibles o **Ajustes → Copias de seguridad (Settings → Backups)** para revisar versiones guardadas. Las comprobaciones de Git se ejecutan sin hacer fetch de remotos.
- **Comprobaciones activas.** Las pruebas MCP pueden iniciar procesos configurados o contactar puntos finales. Revisa las definiciones de proyectos no confiables antes de aprobarlas. Las actualizaciones de uso de Antigravity pueden contactar a su proveedor mediante `agy`. Revisa las comprobaciones automáticas en **Ajustes → General → Análisis (Settings → General → Scans)**.

Consulta [seguridad y acceso local](SECURITY.md) para más detalles. Usa **⇧⌘P** para el Modo de privacidad e inspecciona cada captura de pantalla o informe de diagnóstico antes de compartirlo.

## Herramientas de línea de comandos

Cada paquete también funciona de forma independiente de la aplicación e incluye una demo sin conexión.

| Proyecto | Pruébalo tras instalarlo | Biblioteca Swift |
| --- | --- | --- |
| [MemoPier](https://github.com/Kilbex/MemoPier) | `memopier demo` muestra una decisión y un relevo pasando entre tres agentes. | `MemoPierKit` |
| [MCPTare](https://github.com/Kilbex/MCPTare) | `mcptare demo` compara el número de herramientas, los tiempos de inicio y los tokens estimados de esquema. | `MCPTareKit` |
| [QuotaPier](https://github.com/Kilbex/QuotaPier) | `quotapier demo --compact` previsualiza un indicador de cuota en una línea para tu terminal. | `QuotaPierKit` |

## Integración prevista con Vigla

Herdway integrará una versión mejorada de [Vigla](https://github.com/Kilbex/Vigla) en una próxima actualización. Vigla ejecuta varios agentes de programación en paralelo, asigna a cada uno un árbol de trabajo de Git independiente y revisa los cambios antes de fusionarlos.

## Localización

Herdway admite **English (`en`), 简体中文 (`zh-Hans`), 繁體中文 (`zh-Hant`), 日本語 (`ja`), 한국어 (`ko`), Español (`es`), Français (`fr`) y Deutsch (`de`)**. De forma predeterminada, Herdway sigue las preferencias de idioma de macOS (o `HERDWAY_LANG`). Puedes cambiar de idioma en cualquier momento desde **Ajustes → General → Espacio de trabajo → Idioma (Settings → General → Workspace → Language)**, lo que también sincroniza las etiquetas mostradas de `MCPTareKit`, `QuotaPierKit` y `MemoPierKit`. Las traducciones residen en los Apple String Catalogs estándar en [Herdway/Resources/Localizable.xcstrings](Herdway/Resources/Localizable.xcstrings) y [Herdway/Resources/InfoPlist.xcstrings](Herdway/Resources/InfoPlist.xcstrings); valídalas con `python3 tools/sync-l10n.py --check`.

## Contribuir

Empieza por la [guía de compilación y pruebas](CONTRIBUTING.md). Para una contribución precisa, reproduce un registro de agente faltante o un caso límite de configuración usando archivos sintéticos. Ejecuta el conjunto de pruebas con fixtures sin lanzar agentes reales ni comprobaciones MCP en vivo:

```sh
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  CODE_SIGN_IDENTITY=- test \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests
```

[Registro de cambios](CHANGELOG.md) · [Informar de un problema](https://github.com/Kilbex/Herdway/issues) · [Seguridad](SECURITY.md) · [Licencia MIT](LICENSE) · [Avisos de terceros](NOTICE)
