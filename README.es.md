# mac-use (Español)

Read this in: [English](README.md)

### ¿Por qué usar mac-use?

mac-use está diseñado para funcionar junto con tu uso normal del Mac y con otras herramientas de control del ordenador compatibles. En ventanas nativas, usa por defecto Accesibilidad en segundo plano sobre la ventana exacta que eliges, sin activarla ni mover el puntero físico; el envío en primer plano y el movimiento del puntero del escritorio requieren una petición explícita. Cede el paso mientras escribes en el objetivo o pasas el puntero sobre él; cuando ninguna vía discreta sirve, el agente puede seguir adelante de todos modos, salvo que hayas dicho que no quieres que te interrumpan. Su bloqueo compartido ordena las acciones junto con otras herramientas que respetan el mismo bloqueo, incluido RemoteCode. No se puede garantizar que no haya conflictos con herramientas que no lo utilizan. En Chrome, mac-use abre pestañas en segundo plano, las mantiene renderizando ahí y cede una pestaña en cuanto la seleccionas.

### Requisitos

- macOS 14 o posterior
- Xcode Command Line Tools (`xcode-select --install`)
- Un cliente MCP: Distill, Codex, Claude Code o Grok Build
- Google Chrome solo si quieres usar las herramientas del navegador

### 1. Compilar el servidor MCP

Abre Terminal y ejecuta:

```sh
git clone git@github.com:samuelfaj/mac-use.git
cd mac-use
swift build -c release
```

Si no usas SSH de GitHub, cambia el primer comando por la URL que utilizas normalmente. Conserva esta carpeta después de la instalación. Los clientes MCP de abajo inician el mismo ejecutable desde esta carpeta.

### 2. Conectarlo a tu cliente MCP

Ejecuta **un solo** comando, según el cliente que uses, desde la carpeta `mac-use`:

- **Distill:**

  ```sh
  distill mcp add mac-use -- "$(pwd)/.build/release/mac-use-mcp"
  distill mcp doctor mac-use
  ```

- **Codex:**

  ```sh
  codex mcp add mac-use -- "$(pwd)/.build/release/mac-use-mcp"
  ```

- **Claude Code:**

  ```sh
  claude mcp add --scope user mac-use -- "$(pwd)/.build/release/mac-use-mcp"
  ```

- **Grok Build:**

  ```sh
  grok mcp add --scope user mac-use -- "$(pwd)/.build/release/mac-use-mcp"
  ```

Si el cliente ya estaba abierto, reinícialo después de añadir el servidor. En Claude Code, acepta el servidor si aparece una solicitud. Conserva el repositorio en la misma ruta; cada cliente inicia el ejecutable desde allí.

### Instalar la skill del agente globalmente

Instala la [skill mac-use](skills/mac-use/SKILL.md) incluida en este repositorio para Codex, Claude Code y Distill/Grok Build (que comparten `~/.grok/skills`):

```sh
for root in "$HOME/.codex/skills" "$HOME/.claude/skills" "$HOME/.grok/skills"; do
  mkdir -p "$root/mac-use"
  cp "skills/mac-use/SKILL.md" "$root/mac-use/SKILL.md"
done
```

Inicia una sesión nueva del cliente después de instalarla. La skill exige cerrar los recursos creados por el agente incluso ante errores, preservar los recursos del usuario y verificar la limpieza. El MCP también comunica un recordatorio. Son instrucciones para el agente, no un entorno aislado automático; el perfil compartido de Chrome conserva su historial y los datos de los sitios.

### 3. Permitir el acceso de macOS a las ventanas nativas

Cuando macOS lo solicite, permite **Accesibilidad** y **Grabación de pantalla** para la aplicación que ejecuta tu cliente MCP. Estos permisos solo hacen falta para controlar ventanas nativas de macOS. Puedes usar la herramienta MCP `doctor` sobre una ventana para comprobar los permisos.

### 4. Opcional: configurar Chrome

La extensión de Chrome está incluida en este repositorio. Cárgala en el mismo perfil de Chrome que quieras usar con mac-use:

1. Abre `chrome://extensions`.
2. Activa el **Modo de desarrollador**.
3. Haz clic en **Cargar descomprimida** y selecciona la carpeta `chrome-extension` dentro de la carpeta clonada `mac-use`.
4. Abre los detalles de la extensión y copia su **ID** de 32 letras. La imagen indica dónde encontrarlo.

   ![Página de detalles de la extensión de Chrome con el ID resaltado](docs/images/chrome-extension-id.jpg)

5. En Terminal, desde la carpeta `mac-use`, registra la extensión con el host nativo. Sustituye el ID de ejemplo por el que aparece en Chrome:

   ```sh
   .build/release/mac-use-mcp install-chrome-host ID_DE_32_LETRAS
   ```

6. Haz clic en el icono de mac-use en Chrome. El indicador debe mostrar **ON**. La extensión se conecta sola y se reconecta automáticamente cada 30 segundos si se cae; el clic solo fuerza un reintento inmediato. En tu cliente MCP, llama a `browser_status`; la respuesta debe traer `state: "connected"`. Cualquier otro estado (`busy`, `outdated`, `not_connected`, `not_installed`) viene con una pista que dice qué hacer, y `health_report` incluye la misma comprobación.

La extensión usa la mensajería nativa de Chrome para conectarse al servidor MCP. Si mueves el repositorio o vuelves a cargar la extensión y cambia su ID, ejecuta otra vez el comando de registro con la ruta o el ID nuevos. Usa una ventana normal de Chrome, no el modo incógnito.

### Pruébalo

- Con `OPENROUTER_API_KEY` definida, entrega una tarea entera a `run_subtask`: `{"goal": "Calcula 12 + 34", "target_app": "Calculator"}` para una ventana, o `{"goal": "Abre la página de precios", "browser": true, "url": "https://example.com"}` para una página.
- Para una ventana nativa a mano, llama a `get_ui_tree` con `target_app` y después usa los ids que devuelva.
- Para Chrome a mano, llama a `browser_open` con una dirección `http://` o `https://`. Abre una pestaña nueva en segundo plano y devuelve la página cuando está lista. Las pestañas abiertas por mac-use se colocan en un grupo de pestañas contraído llamado "mac-use"; mover una pestaña fuera del grupo o seleccionarla te devuelve el control. Usa `browser_click`, `browser_type` y `browser_act` con los refs de la página.

`distill mcp doctor` comprueba que el servidor MCP se inicia y ofrece sus herramientas. No comprueba los permisos de macOS ni la conexión con Chrome.

### Opcional: usar cua Spaces cuando estén disponibles

Si la CLI de [cua](https://github.com/trycua/cua) está instalada (`curl -fsSL https://cua.ai/install.sh | sh` y luego `cua auth login`), la herramienta de solo lectura `cua_status` lista tus [cua Spaces](https://spaces.cua.ai/). Los agentes deben preferir un Space, mediante el servidor MCP `cua`, para tareas que no necesiten tus propias apps, archivos o sesiones iniciadas, así tu Mac no se toca. mac-use solo detecta los Spaces; no los controla. Si `cua` no está en el `PATH` del cliente MCP, define `CUA_BIN` con su ruta completa.

### Herramientas de paridad con cua-driver

Inspirados en [cua-driver de trycua/cua](https://github.com/trycua/cua/tree/main/libs/cua-driver), estos grupos amplían las herramientas existentes:

- **Aplicaciones:** `list_apps`, `launch_app`, `kill_app`, `bring_to_front`. Inicia en segundo plano; fuerza la terminación solo de aplicaciones que hayas iniciado. `bring_to_front` activa de forma explícita y persistente; no es una alternativa automática para enviar entrada.
- **Escritorio:** `list_windows`, `get_accessibility_tree` (resumen de aplicaciones y ventanas), `get_desktop_state` (captura de toda la pantalla), `get_screen_size`, `get_cursor_position`, `move_cursor`. El movimiento con ámbito de ventana solo actualiza la superposición del agente; `scope: "desktop"` mueve el puntero real.
- **Entrada:** `click`, `double_click`, `right_click`, `drag`, `scroll`, `type_text`, `press_key`, `hotkey` y las herramientas de entrada existentes. El segundo plano es el modo predeterminado. Las herramientas que exponen `delivery_mode` aceptan `"background"` o `"foreground"`; solo un `delivery_mode: "foreground"` explícito activa temporalmente el objetivo y restaura después la aplicación anterior. Las mutaciones se rechazan con `human_activity` cuando la protección detecta al usuario en el objetivo. El agente busca primero una vía que no te moleste; si no la hay, repite la llamada con `allow_while_user_active: true`, salvo que hayas dicho que no quieres que te interrumpan.
- **Menús y geometría de ventana:** `invoke_menu` recorre una ruta exacta de menú y rechaza elementos ausentes, ambiguos o deshabilitados; `set_value` modifica un control compatible; `set_window_frame` cambia posición y tamaño y los verifica mediante lectura posterior.
- **Verificación:** `verify_state` devuelve `pass`, `fail` o `unknown` para expectativas estructuradas y comprobaciones en lenguaje natural mediante `expect.criteria`, evaluadas por el modelo de decisión (de 1 a 8 cadenas no vacías, de hasta 200 caracteres cada una; por ejemplo, `expect: {"criteria": ["El botón Guardar está visible"]}`). Un resultado desconocido no demuestra el éxito.
- **Portapapeles:** `clipboard_read` (texto solo con `include_text: true`) y `clipboard_write` (texto, imagen o archivo). Registra el contenido anterior antes de sobrescribirlo y restáuralo solo si el usuario no lo ha cambiado desde entonces.
- **Configuración, permisos y diagnóstico:** `get_config`, `set_config`, `check_permissions`, `health_report` y `doctor`. La configuración se guarda en `~/.mac-use/config.json`; usa el diagnóstico para comprobar los requisitos de la plataforma en vez de dar por disponibles permisos o utilidades.
- **Sesiones y cursor del agente:** `start_session`, `end_session`, `get_session_state`; `set_agent_cursor_enabled`, `set_agent_cursor_theme`, `set_agent_cursor_motion`, `get_agent_cursor_state`. La superposición visual deja pasar los clics, no toma el foco y nunca mueve el puntero real. Registra la identidad de la sesión y termina las sesiones que inicies.
- **Grabación y reproducción de trayectorias:** `start_recording`, `stop_recording`, `get_recording_state`, `replay_trajectory`. Cada `turn-0000N/` guarda `action.json`, `before.png` y `after.png`. El vídeo opcional usa ScreenCaptureKit en macOS 15+; en otras versiones se omite. Detén las grabaciones que inicies. Pueden contener argumentos de acciones e imágenes sensibles; protege los archivos. La reproducción repite acciones reales y exige la misma autorización y las mismas comprobaciones que la ejecución en directo.
- **Pestaña propia de Chrome:** las herramientas existentes `browser_open`, `browser_snapshot`, `browser_act`, `browser_close`, `browser_status`, más `browser_navigate`, `browser_click`, `browser_type` (`insert_text` o `keystrokes`), `browser_pointer` (pasar el puntero, clic derecho, doble clic, desplazamiento, arrastre), `browser_dialog` (inspeccionar, aceptar, descartar, texto de un diálogo de entrada), `browser_set_input_files`, `browser_download` y `page` (`execute_javascript`, `get_text`, `query_dom`, `click_element`, `insert_text`, `type_keystrokes`). Solo actúan sobre la pestaña de la sesión, nunca sobre pestañas arbitrarias del usuario. Las referencias valen mientras exista la página; cede el control cuando el usuario lo tome.

La extensión de Chrome añade los permisos `"debugger"` y `"downloads"` para entrada de confianza, diálogos, selección de archivos y descargas. Recarga la extensión actualizada y acepta los nuevos permisos si se solicitan. Chrome muestra su barra amarilla de **depuración** desde `browser_open` hasta `browser_close`: el depurador sigue conectado para que la pestaña en segundo plano continúe renderizando y Chrome no la congele. Esto no concede control sobre otras pestañas.

Las herramientas nativas requieren Accesibilidad y, para capturas, Grabación de pantalla. Se conservan las herramientas AX y las restricciones de foco anteriores; las nuevas herramientas de entrada exponen modos de envío explícitos.

### Modelo de decisión primero

Un modelo de decisión es la principal ventaja. El LLM de la sesión tarda segundos en elegir cada paso; el modelo de decisión tarda alrededor de medio segundo y puede elegir varios a la vez. Úsalo en este orden:

- `run_subtask` para todo lo que tenga dos o más pasos en una ventana o en la pestaña propia de Chrome. Pulsa, rellena y comprueba a cerca de un segundo por paso y devuelve la pantalla final.
- `wait_for` con `criteria` y `verify_state` con `expect.criteria`, para condiciones que ningún texto exacto indica.
- `query` en `get_ui_tree` y `browser_snapshot`. Cuando ninguna fila contiene las palabras, el modelo busca la fila que significa lo mismo; por ejemplo, `save` encuentra `Guardar`.
- `jev_decide` para un consejo sin acción.

Los nombres de las herramientas conservan el prefijo `jev` por compatibilidad.

Con `OPENROUTER_API_KEY`, toda decisión va a `nace-ai/drex-max-v2` de Nace.AI en OpenRouter. `liquid/d1.3-ultra` de Liquid (mismo endpoint y misma clave) solo responde cuando drex-max-v2 no está disponible: error de red, timeout (3 s para texto, 10 s con imagen) o HTTP 404, 408, 429 o 5xx. Tras un tiempo de espera agotado, durante 15 s se consulta primero el modelo de respaldo, y cuando ninguno de los dos responde, se consulta una vez más al que estaba ocupado (429). Una solicitud rechazada (HTTP 400, 401, 402 o 422) es un error y nunca se repite en el fallback. Sin `OPENROUTER_API_KEY`, `JEV_API_KEY` o `TYPESAFE_API_KEY` llaman directamente al Jev de TypeSafe, sin fallback. Cada respuesta indica en `engine` el modelo que decidió; una respuesta de fallback añade `fallback_reason` y está menos calibrada que drex-max-v2.

Lo que estas llamadas envían a OpenRouter y al proveedor del modelo puede contener información privada:

| Llamada | Qué se envía |
| --- | --- |
| `run_subtask` | El objetivo, los nombres y valores de `inputs` y lo que muestra la ventana o página: texto, etiquetas, valores de los campos y líneas de OCR, con los valores de `secret_inputs` ocultos. Una captura de la ventana solo se envía cuando el texto deja al modelo con dudas o atascado, y nunca si hay `secret_inputs`. |
| Criterios de `verify_state`, `jev_decide` nativo | Etiquetas filtradas, título de la ventana y los criterios o el objetivo, más una captura de la ventana exacta de como máximo 1024 px en su lado mayor. `verify_state` también envía el texto estático. Los valores de los campos nunca se envían como texto, pero la captura muestra todo lo que muestra la ventana. |
| Criterios de `wait_for`, `jev_decide` con `browser: true` | Etiquetas filtradas de la página; `wait_for` también envía el texto de la página. Ninguna captura. |
| Una `query` que no encuentra nada | Las filas de la ventana o página sin los valores de los campos. |

Una ventana con un campo de contraseña nunca se captura, y el valor de las contraseñas nunca se lee. La captura está porque una exportación terminada, un interruptor ya activado o una subida en curso a menudo solo se ven en los píxeles. Los resultados de las dos llamadas que la adjuntan incluyen `image_attached`, e `image_skip_reason` cuando no se envió.

Sin clave, usa los candidatos o la evidencia local devueltos con el LLM de la sesión; no afirmes que una comprobación del modelo pasó. Un error del modelo configurado no implica éxito ni permiso para actuar. El modelo asesora; nunca autoriza acciones con consecuencias.

`jev_decide` sugiere un paso. Con clave, la respuesta también incluye hasta tres `alternatives`, sus `signals` (`complete`, `consequential`, `authorized`) y un `reason` cuando devuelve `BLOCKED`, para que el LLM de tu sesión revise la sugerencia o te pregunte. Sin clave, devuelve candidatos seguros para que el LLM de la sesión elija. Si los modelos configurados fallan, la herramienta devuelve un error en lugar de cambiar en silencio. Ninguna de las dos opciones hace clic.

### Herramientas de ventanas nativas

- Las lecturas (`get_ui_tree`, `screenshot`, `verify_state`, `wait_for`, `run_subtask`, `jev_decide`, `doctor`) aceptan `target_app`, el nombre o el bundle id de la app, en lugar del id de la ventana. Se usa la ventana con foco de la app, y la respuesta dice cuál fue y cuáles son las otras. Las acciones requieren `target_pid` y `target_window_id` exactos.
- `get_ui_tree` devuelve una fila por elemento (`- [ax_12] AXButton "Save"`), 250 por defecto. `query` trae solo las filas que coinciden, con sus ancestros, `max_elements` cambia el límite y `format: "json"` devuelve el árbol anidado. Las listas largas traen las filas visibles; una búsqueda que no encuentra nada en ellas busca también en las ocultas.
- Un elemento conserva su id `ax_<n>` mientras exista, entre lecturas y resultados; un id de una lectura anterior funciona con el `state_token` de la última. `stale_state_token` significa que ese elemento cambió o desapareció, o que el token ya tiene más de ocho lecturas.
- Las acciones responden con lo que hicieron: las filas que cambiaron, o una captura cuando trabajas con `x`,`y` o leíste la ventana por última vez como imagen (`observe` lo elige). `windows_opened` lista las ventanas nuevas con sus ids y `window_closed` avisa de que la acción cerró su propia ventana. No hace falta volver a leer la ventana.
- `wait_for` vuelve en cuanto aparece un `text`, desaparece un `text_gone`, coincide un título o `url_contains`, se abre o se cierra una ventana, nada cambia durante 1,5 s (`stable`) o se cumplen los `criteria`, en una ventana o, con `browser: true`, en la pestaña propia. Espera como máximo 50 s y devuelve lo que cambió.
- `screenshot` se reduce a `max_image_dimension` en su lado mayor (1366 por defecto, `0` para el cuadro nativo) e indica `image_size`. Las coordenadas de clic son píxeles de esa imagen.
- Los resultados de las acciones traen `effect`: `ui_changed` cuando la app reaccionó, si no `unverified`. Una ventana de Chromium totalmente cubierta por otras no recibe entrada, y el resultado lo avisa.
- `press_key` y `hotkey` aceptan `element_id` para dar el foco a un elemento antes. En `type_text`, un salto de línea o tabulación es una pulsación real de Return o Tab.
- `run_steps` ejecuta varias llamadas de una vez, se detiene en el primer fallo y devuelve lo que cambiaron, o la imagen de la última. Los argumentos desconocidos se rechazan con la lista de los aceptados. Los antiguos `left_click`, `right_click`, `type`, `key`, `mouse_move` y `cursor_position` siguen funcionando, pero ya no aparecen en la lista.
- Pulsa Esc dos veces en menos de un segundo para detener `run_steps` o `run_subtask` antes del siguiente paso.
- `click_element` y `set_value` aceptan `element_id` o `role` más `label`, nunca ambos. `click_element` en una fila o celda de una lista selecciona la fila. `set_value` rellena campos y combos, ajusta controles deslizantes y casillas, y elige elementos de menús emergentes. `menu_shortcut` pulsa el elemento de menú habilitado asociado a un atajo como `MOD+S`.
- `get_ui_tree` acepta `ocr: auto|always|never`. El texto OCR se añade tras el árbol en una línea `ocr:` y requiere permiso de Grabación de pantalla; sin él se devuelve el árbol con un `ocr_error`.
- Las ventanas minimizadas y las apps ocultas funcionan con las herramientas solo AX (`get_ui_tree`, `click_element`, `set_value`, `menu_shortcut`). Las herramientas anteriores de puntero y teclado necesitan antes una petición explícita de `restore_window`; las nuevas siguen las reglas de envío indicadas arriba.
- Las mutaciones esperan a que la interfaz se estabilice y devuelven un token de estado nuevo con `settle_ms`. `launch_app` espera hasta 3 s a la primera ventana.
- `jev_decide` también acepta `allowed_risks` (`delete`, `send`, `purchase`, `close`: los controles de estas categorías se ocultan salvo que se indiquen), `min_confidence` y `min_margin` (0 a 1).
- `run_subtask` requiere `OPENROUTER_API_KEY` o una clave de Jev. Pasa `goal` y dónde: `target_app`, o `target_pid` y `target_window_id`, o `browser: true` con una `url` opcional. Opcionales: `verification` (hasta 8 criterios; sin ellos vale el propio objetivo), `constraints`, `inputs`, `max_actions` (por defecto 30), `shortcuts`, `allowed_risks`, `secret_inputs` (claves de `inputs` cuyos valores se escriben pero nunca se muestran al modelo ni se devuelven), `dry_run`, `min_confidence`, `min_margin`. Da a cada input el nombre de su campo, porque el modelo ve los nombres. Los que no se escribieron ni se usaron de otra forma, como al elegirlos en una lista, aparecen en `inputs_not_typed`; eso lo juzga el modelo por los pasos y el último estado de los campos, así que compruébalo antes de repetir algo. El texto escrito sale solo de `inputs`, de las comillas dobles del objetivo o de las opciones que muestra una lista. Un formulario se rellena y se envía con una sola decisión, porque se pregunta por todos los campos a la vez; en lo demás, una decisión puede indicar hasta cuatro pasos. Los pasos posteriores al primero solo se dan mientras la pantalla siga mostrando aquello sobre lo que se planearon. Enter cuenta como `send`: donde enviaría un mensaje o presentaría algo a alguien, el paso se rechaza, salvo que `allowed_risks` incluya `send`. Un enlace con más de seis palabras es casi siempre un titular; por eso, en esos casos, el modelo responde si el enlace es una orden. Un paso que abre otra pestaña en Chrome termina la ejecución con la dirección de esa pestaña, también en `tab_opened`. Un paso solo se da una segunda vez cuando el modelo concluye que el objetivo lo necesita de nuevo, por ejemplo un número de veces o para otro elemento. Si no, la ejecución termina con `NEEDS_AGENT`, porque el paso puede haber funcionado sin mostrar nada: busca su efecto antes de repetirlo. Cuando la ejecución termina completa y el último clic no mostró efecto, `reason` lo indica. Devuelve `SUBTASK_COMPLETE`, `BLOCKED`, `NEEDS_INPUT`, `NEEDS_AGENT` o `DRY_RUN` con la pantalla final en `screen`, y se detiene a los 45 s para que lo llames de nuevo.
- Las páginas de Chrome se leen como filas en el orden del documento: el texto tal cual, los controles como `[ref] rol "nombre" = "valor"` con su estado. `browser_open` y `browser_navigate` devuelven la página cuando su texto deja de crecer, lo que puede ser mucho antes del evento de carga, y las acciones esperan las solicitudes que provocaron y devuelven solo las filas que cambiaron. Un control conserva su `ref` mientras exista la página; si cambió entretanto, la acción se rechaza diciendo qué es ahora. Un botón que solo tiene un icono aparece con el nombre del icono. Un enlace o formulario que abriría otra pestaña se sigue en la propia pestaña de mac-use, y una pestaña abierta por un script se indica en `tab_opened`. `query` en cualquiera de ellas trae solo las filas que coinciden. De una página larga siempre se muestra el final, porque allí suelen estar los diálogos y los mensajes. Se incluyen el shadow DOM y los elementos corrientes que actúan como botones; el contenido de los iframes no.
- `page` con `execute_javascript` espera las promesas, acepta `return` y `await` y devuelve solo el resultado, más las filas que cambiaron cuando el script modificó la página.

### Si Chrome muestra "Specified native messaging host not found"

Falta el registro del host nativo o el ID registrado no coincide con el de la extensión. Desde la carpeta `mac-use`, ejecuta de nuevo el comando de registro con el ID actual de `chrome://extensions`. Después, haz clic en el icono de la extensión para conectarla. Comprueba que `.build/release/mac-use-mcp` siga en la misma ruta y que la extensión esté cargada en el perfil de Chrome que estás usando.

### Privacidad y control

La extensión de Chrome puede leer el texto de las páginas y los valores de los formularios, excepto las contraseñas. Puede hacer clic, rellenar campos, escribir y desplazarse en las pestañas que abrió. Nunca actúa en una pestaña que no abrió. Si seleccionas una pestaña automatizada, recuperas el control; el agente solo sigue en ella cuando el trabajo no puede pasar a una pestaña nueva en segundo plano y no has pedido que no te interrumpan. Al ejecutar `browser_close` o desconectarse la extensión, intenta cerrar únicamente las pestañas que creó y que siguen inactivas y no fueron seleccionadas por el usuario. Chrome no puede hacer atómicas la comprobación de actividad y la eliminación de la pestaña; por eso, una selección que coincida con la eliminación todavía podría cerrarse. El contenido y las capturas de las páginas quedan visibles para tu sesión de Distill, y las llamadas indicadas en "Modelo de decisión primero" envían partes de él a OpenRouter. No uses estas herramientas en páginas con información que no quieras compartir con ellos. La extensión solicita acceso a sitios HTTP y HTTPS para poder trabajar en las páginas que le pidas abrir.

### Agradecimientos

Gracias a [shhivv](https://github.com/shhivv) y [arc-cua](https://github.com/shhivv/arc-cua), la inspiración para `run_subtask`, `set_value`, `menu_shortcut`, `allowed_risks`, `secret_inputs`, la percepción por OCR, la estabilización de la interfaz y los ids de elementos.
