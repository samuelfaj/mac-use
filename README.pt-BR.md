# mac-use (Português do Brasil)

Read this in: [English](README.md)

### Por que usar o mac-use?

O mac-use foi feito para conviver com o uso normal do Mac e com outras ferramentas de controle do computador que sejam compatíveis. Em janelas nativas, ele usa por padrão Acessibilidade em segundo plano na janela exata que você escolheu, sem ativá-la nem mover o cursor físico; o envio em primeiro plano e o movimento do ponteiro do desktop exigem pedido explícito. Ele cede a vez enquanto você digita no alvo ou passa o cursor sobre ele; quando nenhum caminho discreto resolve, o agente pode seguir em frente mesmo assim, a menos que você tenha dito que não quer ser interrompido. O bloqueio compartilhado coordena as ações com outras ferramentas que respeitam o mesmo bloqueio, incluindo o RemoteCode. Não é possível garantir que ferramentas que ignoram esse bloqueio não entrem em conflito. No Chrome, o mac-use abre abas em segundo plano, mantém essas abas renderizando ali e cede a aba assim que você a seleciona.

### O que você precisa

- macOS 14 ou mais recente
- Xcode Command Line Tools (`xcode-select --install`)
- Um cliente MCP: Distill, Codex, Claude Code ou Grok Build
- Google Chrome somente se você quiser usar as ferramentas do navegador

### 1. Compile o servidor MCP

Abra o Terminal e execute:

```sh
git clone git@github.com:samuelfaj/mac-use.git
cd mac-use
swift build -c release
```

Se você não usa SSH do GitHub, substitua o primeiro comando pela URL que costuma usar. Mantenha essa pasta no mesmo lugar depois da instalação. Os clientes MCP abaixo iniciam o mesmo executável dentro dessa pasta.

### 2. Conecte ao seu cliente MCP

Execute **apenas um** comando, de acordo com o cliente que você usa, dentro da pasta `mac-use`:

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

Se o cliente já estiver aberto, reinicie-o depois de adicionar o servidor. No Claude Code, aprove o servidor se aparecer uma solicitação. Mantenha o repositório no mesmo caminho; cada cliente inicia o executável a partir dele.

### Instale a skill do agente globalmente

Instale a [skill mac-use](skills/mac-use/SKILL.md) incluída neste repositório para Codex, Claude Code e Distill/Grok Build (que compartilham `~/.grok/skills`):

```sh
for root in "$HOME/.codex/skills" "$HOME/.claude/skills" "$HOME/.grok/skills"; do
  mkdir -p "$root/mac-use"
  cp "skills/mac-use/SKILL.md" "$root/mac-use/SKILL.md"
done
```

Inicie uma nova sessão do cliente após instalar. A skill exige fechar os recursos criados pelo agente inclusive em caso de erro, preservar os recursos do usuário e verificar a limpeza. O MCP também fornece um lembrete. São instruções para o agente, não um isolamento automático; o perfil compartilhado do Chrome mantém histórico e dados dos sites.

### 3. Permita o acesso do macOS às janelas nativas

Quando o macOS solicitar, permita **Acessibilidade** e **Gravação de Tela** para o aplicativo que inicia seu cliente MCP. Essas permissões são necessárias apenas para controlar janelas nativas do macOS. Você pode usar a ferramenta MCP `doctor` em uma janela para verificar as permissões.

### 4. Opcional: configure o Chrome

A extensão do Chrome está incluída neste repositório. Carregue-a no mesmo perfil do Chrome que pretende usar com o mac-use:

1. Abra `chrome://extensions`.
2. Ative o **Modo do desenvolvedor**.
3. Clique em **Carregar sem compactação** e selecione a pasta `chrome-extension` dentro da pasta clonada `mac-use`.
4. Abra os detalhes da extensão e copie o **ID** de 32 letras. A imagem mostra onde encontrá-lo.

   ![Página de detalhes da extensão do Chrome com o ID destacado](docs/images/chrome-extension-id.jpg)

5. No Terminal, dentro da pasta `mac-use`, registre a extensão com o host nativo. Troque o ID de exemplo pelo ID exibido no Chrome:

   ```sh
   .build/release/mac-use-mcp install-chrome-host SEU_ID_DE_32_LETRAS
   ```

6. Clique no ícone da extensão mac-use no Chrome. O indicador deve mostrar **ON**. A extensão se conecta sozinha e reconecta automaticamente a cada 30 segundos se cair; o clique só força uma nova tentativa imediata. No seu cliente MCP, chame `browser_status`; a resposta deve trazer `state: "connected"`. Qualquer outro estado (`busy`, `outdated`, `not_connected`, `not_installed`) vem com uma dica dizendo o que fazer, e o `health_report` inclui a mesma verificação.

A extensão usa o sistema de mensagens nativas do Chrome para se conectar ao servidor MCP. Se você mover o repositório ou recarregar a extensão e o ID mudar, execute novamente o comando de registro com o caminho ou ID atualizado. Use uma janela normal do Chrome, não o modo anônimo.

### Teste

- Com `OPENROUTER_API_KEY` definida, entregue uma tarefa inteira ao `run_subtask`: `{"goal": "Calcule 12 + 34", "target_app": "Calculator"}` para uma janela, ou `{"goal": "Abra a página de preços", "browser": true, "url": "https://example.com"}` para uma página.
- Para uma janela nativa à mão, chame `get_ui_tree` com `target_app` e depois use os ids que ele devolver.
- Para o Chrome à mão, chame `browser_open` com um endereço `http://` ou `https://`. Ele abre uma nova aba em segundo plano e devolve a página quando ela está pronta. As abas abertas pelo mac-use são colocadas em um grupo de abas recolhido chamado "mac-use"; mover uma aba para fora do grupo ou selecioná-la devolve o controle a você. Use `browser_click`, `browser_type` e `browser_act` com os refs da página.

`distill mcp doctor` verifica se o servidor MCP inicia e disponibiliza as ferramentas. Ele não verifica as permissões do macOS nem a conexão com o Chrome.

### Opcional: use cua Spaces quando disponível

Se a CLI do [cua](https://github.com/trycua/cua) estiver instalada (`curl -fsSL https://cua.ai/install.sh | sh` e depois `cua auth login`), a ferramenta somente leitura `cua_status` lista seus [cua Spaces](https://spaces.cua.ai/). Os agentes devem preferir um Space, pelo servidor MCP `cua`, para tarefas que não precisam dos seus próprios apps, arquivos ou sessões logadas, assim seu Mac não é mexido. O mac-use apenas detecta os Spaces; ele não os controla. Se o `cua` estiver fora do `PATH` do cliente MCP, defina `CUA_BIN` com o caminho completo.

### Ferramentas de paridade com cua-driver

Inspirados no [cua-driver do trycua/cua](https://github.com/trycua/cua/tree/main/libs/cua-driver), estes grupos ampliam as ferramentas existentes:

- **Aplicativos:** `list_apps`, `launch_app`, `kill_app`, `bring_to_front`. Inicie em segundo plano; force o encerramento somente de aplicativos que você iniciou. `bring_to_front` ativa de forma explícita e persistente; não é uma alternativa automática para enviar entrada.
- **Desktop:** `list_windows`, `get_accessibility_tree` (resumo de aplicativos e janelas), `get_desktop_state` (captura da tela inteira), `get_screen_size`, `get_cursor_position`, `move_cursor`. O movimento com escopo de janela só atualiza a sobreposição do agente; `scope: "desktop"` move o ponteiro real.
- **Entrada:** `click`, `double_click`, `right_click`, `drag`, `scroll`, `type_text`, `press_key`, `hotkey` e as ferramentas de entrada existentes. Segundo plano é o padrão. As ferramentas que expõem `delivery_mode` aceitam `"background"` ou `"foreground"`; somente um `delivery_mode: "foreground"` explícito ativa temporariamente o alvo e restaura o aplicativo anterior depois. As mutações são recusadas com `human_activity` quando a proteção detecta o usuário no alvo. O agente primeiro procura um caminho que não atrapalhe você; se não houver, ele repete a chamada com `allow_while_user_active: true`, a menos que você tenha dito que não quer ser interrompido.
- **Menus e geometria da janela:** `invoke_menu` percorre um caminho exato de menu e recusa itens ausentes, ambíguos ou desabilitados; `set_value` altera um controle compatível; `set_window_frame` muda posição e tamanho e verifica por leitura posterior.
- **Verificação:** `verify_state` retorna `pass`, `fail` ou `unknown` para expectativas estruturadas e verificações em linguagem natural com `expect.criteria`, avaliadas pelo modelo de decisão (de 1 a 8 strings não vazias, com até 200 caracteres cada; por exemplo, `expect: {"criteria": ["O botão Salvar está visível"]}`). Um resultado desconhecido não comprova sucesso.
- **Área de transferência:** `clipboard_read` (texto somente com `include_text: true`) e `clipboard_write` (texto, imagem ou arquivo). Registre o conteúdo anterior antes de sobrescrever e restaure somente se o usuário não tiver alterado o conteúdo desde então.
- **Configuração, permissões e diagnóstico:** `get_config`, `set_config`, `check_permissions`, `health_report` e `doctor`. A configuração fica em `~/.mac-use/config.json`; use o diagnóstico para verificar os requisitos da plataforma em vez de presumir que permissões ou utilitários estão disponíveis.
- **Sessões e cursor do agente:** `start_session`, `end_session`, `get_session_state`; `set_agent_cursor_enabled`, `set_agent_cursor_theme`, `set_agent_cursor_motion`, `get_agent_cursor_state`. A sobreposição visual deixa os cliques passarem, não toma o foco e nunca move o ponteiro real. Registre a identidade da sessão e encerre as sessões que iniciar.
- **Gravação e reprodução de trajetórias:** `start_recording`, `stop_recording`, `get_recording_state`, `replay_trajectory`. Cada `turn-0000N/` guarda `action.json`, `before.png` e `after.png`. O vídeo opcional usa ScreenCaptureKit no macOS 15+; em outras versões, ele é omitido. Pare as gravações que iniciar. Elas podem conter argumentos de ações e imagens sensíveis; proteja os arquivos. A reprodução repete ações reais e exige a mesma autorização e as mesmas verificações da execução ao vivo.
- **Aba própria do Chrome:** as ferramentas existentes `browser_open`, `browser_snapshot`, `browser_act`, `browser_close`, `browser_status`, mais `browser_navigate`, `browser_click`, `browser_type` (`insert_text` ou `keystrokes`), `browser_pointer` (passar o ponteiro, clique direito, clique duplo, rolagem, arraste), `browser_dialog` (inspecionar, aceitar, dispensar, texto de um diálogo de entrada), `browser_set_input_files`, `browser_download` e `page` (`execute_javascript`, `get_text`, `query_dom`, `click_element`, `insert_text`, `type_keystrokes`). Atuam somente na aba da sessão, nunca em abas arbitrárias do usuário. As referências valem enquanto a página existir; ceda o controle quando o usuário assumir.

A extensão do Chrome adiciona as permissões `"debugger"` e `"downloads"` para entrada confiável, diálogos, seleção de arquivos e downloads. Recarregue a extensão atualizada e aprove os novos pedidos de permissão. O Chrome mostra sua barra amarela de **depuração** do `browser_open` até o `browser_close`: o depurador fica conectado para que a aba em segundo plano continue renderizando e o Chrome não a congele. Isso não concede controle sobre outras abas.

As ferramentas nativas exigem Acessibilidade e, para capturas, Gravação de Tela. As ferramentas AX e as proteções de foco anteriores continuam disponíveis; as novas ferramentas de entrada expõem modos de envio explícitos.

### Modelo de decisão primeiro

Um modelo de decisão é a principal vantagem. O LLM da sessão leva segundos para escolher cada passo; o modelo de decisão leva cerca de meio segundo e pode escolher vários de uma vez. Use nesta ordem:

- `run_subtask` para tudo que tiver dois ou mais passos em uma janela ou na aba própria do Chrome. Ele clica, preenche e confere a cerca de um segundo por passo e devolve a tela final.
- `wait_for` com `criteria` e `verify_state` com `expect.criteria`, para condições que nenhum texto exato indica.
- `query` em `get_ui_tree` e `browser_snapshot`. Quando nenhuma linha contém as palavras, o modelo procura a linha que significa o mesmo; por exemplo, `save` encontra `Salvar`.
- `jev_decide` para um conselho sem ação.

Os nomes das ferramentas mantêm o prefixo `jev` por compatibilidade.

Com `OPENROUTER_API_KEY`, toda decisão vai para o `nace-ai/drex-max-v2` da Nace.AI no OpenRouter. O `liquid/d1.3-ultra` da Liquid (mesmo endpoint e mesma chave) só responde quando o drex-max-v2 está inacessível: erro de rede, timeout (3 s para texto, 10 s com imagem) ou HTTP 404, 408, 429 ou 5xx. Depois de um timeout, o modelo reserva é consultado primeiro durante 15 s, e quando nenhum dos dois responde, o que estava ocupado (429) é consultado mais uma vez. Uma requisição rejeitada (HTTP 400, 401, 402 ou 422) é erro e nunca é repetida no fallback. Sem `OPENROUTER_API_KEY`, `JEV_API_KEY` ou `TYPESAFE_API_KEY` chamam o Jev da TypeSafe diretamente, sem fallback. Toda resposta informa em `engine` o modelo que decidiu; uma resposta de fallback traz também `fallback_reason` e é menos calibrada que o drex-max-v2.

O que essas chamadas enviam ao OpenRouter e ao provedor do modelo pode conter informações privadas:

| Chamada | O que é enviado |
| --- | --- |
| `run_subtask` | O objetivo, os nomes e valores de `inputs` e o que a janela ou página mostra: texto, rótulos, valores dos campos e linhas de OCR, com os valores de `secret_inputs` ocultados. Uma captura da janela só vai quando o texto deixa o modelo em dúvida ou travado, e nunca quando há `secret_inputs`. |
| Critérios do `verify_state`, `jev_decide` nativo | Rótulos filtrados, título da janela e os critérios ou o objetivo, mais uma captura da janela exata com no máximo 1024 px no lado maior. O `verify_state` também envia o texto estático. Valores de campos nunca vão como texto, mas a captura mostra tudo o que a janela mostra. |
| Critérios do `wait_for`, `jev_decide` com `browser: true` | Rótulos filtrados da página; o `wait_for` também envia o texto da página. Nenhuma captura. |
| Uma `query` que não encontra nada | As linhas da janela ou página sem os valores dos campos. |

Uma janela com campo de senha nunca é capturada, e o valor de senhas nunca é lido. A captura existe porque uma exportação concluída, uma chave que já está ligada ou um upload em andamento muitas vezes só aparecem nos pixels. Os resultados das duas chamadas que a anexam trazem `image_attached`, e `image_skip_reason` quando ela não foi enviada.

Sem chave, use os candidatos ou as evidências locais retornados com o LLM da sessão; não afirme que uma verificação do modelo passou. Um erro do modelo configurado não significa sucesso nem permissão para agir. O modelo aconselha; nunca autoriza ações com consequências.

`jev_decide` sugere um passo. Com chave, a resposta também traz até três `alternatives`, seus `signals` (`complete`, `consequential`, `authorized`) e um `reason` quando retorna `BLOCKED`, para o LLM da sessão conferir a sugestão ou perguntar a você. Sem chave, retorna candidatos seguros para o LLM da sessão escolher. Se os modelos configurados falharem, a ferramenta retorna erro em vez de trocar em silêncio. Nenhum dos dois caminhos clica em nada.

### Ferramentas de janelas nativas

- As leituras (`get_ui_tree`, `screenshot`, `verify_state`, `wait_for`, `run_subtask`, `jev_decide`, `doctor`) aceitam `target_app`, o nome ou o bundle id do app, no lugar do id da janela. Vale a janela em foco do app, e a resposta diz qual foi e quais são as outras. As ações exigem `target_pid` e `target_window_id` exatos.
- `get_ui_tree` devolve uma linha por elemento (`- [ax_12] AXButton "Save"`), 250 por padrão. `query` traz só as linhas que combinam, com seus ancestrais, `max_elements` muda o limite e `format: "json"` devolve a árvore aninhada. Listas longas trazem as linhas visíveis; uma busca que não acha nada nelas procura também nas ocultas.
- Um elemento mantém seu id `ax_<n>` enquanto existir, entre leituras e resultados; um id de uma leitura anterior funciona com o `state_token` da última. `stale_state_token` significa que aquele elemento mudou ou sumiu, ou que o token já tem mais de oito leituras.
- As ações respondem com o que fizeram: as linhas que mudaram, ou uma captura quando você trabalha com `x`,`y` ou leu a janela por último como imagem (`observe` escolhe). `windows_opened` lista as janelas novas com seus ids e `window_closed` avisa que a ação fechou a própria janela. Não é preciso ler a janela de novo.
- `wait_for` volta assim que um `text` aparece, um `text_gone` some, um título ou `url_contains` combina, uma janela abre ou fecha, nada muda por 1,5 s (`stable`) ou os `criteria` valem, em uma janela ou, com `browser: true`, na aba própria. Espera no máximo 50 s e devolve o que mudou.
- `screenshot` é reduzido para `max_image_dimension` no lado maior (1366 por padrão, `0` para o quadro nativo) e informa `image_size`. As coordenadas de clique são pixels dessa imagem.
- Os resultados das ações trazem `effect`: `ui_changed` quando o app reagiu, senão `unverified`. Uma janela do Chromium totalmente coberta por outras não recebe entrada, e o resultado avisa.
- `press_key` e `hotkey` aceitam `element_id` para dar foco a um elemento antes. Em `type_text`, uma quebra de linha ou tabulação vira a tecla Return ou Tab de verdade.
- `run_steps` executa várias chamadas de uma vez, para na primeira falha e devolve o que elas mudaram, ou a imagem da última. Argumentos desconhecidos são recusados com a lista dos aceitos. Os antigos `left_click`, `right_click`, `type`, `key`, `mouse_move` e `cursor_position` continuam funcionando, mas não aparecem mais na lista.
- Aperte Esc duas vezes em até um segundo para parar `run_steps` ou `run_subtask` antes do próximo passo.
- `click_element` e `set_value` aceitam `element_id` ou `role` mais `label`, nunca os dois. `click_element` numa linha ou célula de uma lista seleciona a linha. `set_value` preenche campos e combos, ajusta sliders e caixas de seleção e escolhe itens de menus pop-up. `menu_shortcut` aciona o item de menu habilitado associado a um atalho como `MOD+S`.
- `get_ui_tree` aceita `ocr: auto|always|never`. O texto OCR é anexado após a árvore em uma linha `ocr:` e exige permissão de Gravação de Tela; sem ela, a árvore volta com um `ocr_error`.
- Janelas minimizadas e apps ocultos funcionam com as ferramentas somente AX (`get_ui_tree`, `click_element`, `set_value`, `menu_shortcut`). As ferramentas anteriores de ponteiro e teclado precisam antes de um pedido explícito de `restore_window`; as novas seguem as regras de envio acima.
- As mutações esperam a interface estabilizar e retornam um token de estado novo com `settle_ms`. `launch_app` espera até 3 s pela primeira janela.
- `jev_decide` também aceita `allowed_risks` (`delete`, `send`, `purchase`, `close`: controles dessas categorias ficam ocultos, a menos que listados), `min_confidence` e `min_margin` (0 a 1).
- `run_subtask` exige `OPENROUTER_API_KEY` ou uma chave do Jev. Passe `goal` e onde: `target_app`, ou `target_pid` e `target_window_id`, ou `browser: true` com uma `url` opcional. Opcionais: `verification` (até 8 critérios; sem eles vale o próprio objetivo), `constraints`, `inputs`, `max_actions` (padrão 30), `shortcuts`, `allowed_risks`, `secret_inputs` (chaves de `inputs` cujos valores são digitados mas nunca mostrados ao modelo nem retornados), `dry_run`, `min_confidence`, `min_margin`. Dê a cada input o nome do campo, porque o modelo vê os nomes. Os que não foram digitados nem usados de outra forma, como ao escolhê-los em uma lista, aparecem em `inputs_not_typed`; quem julga isso é o modelo, pelos passos e pelo último estado dos campos, então confira antes de repetir algo. O texto digitado vem somente de `inputs`, das aspas duplas no objetivo ou das opções que uma lista mostra. Um formulário é preenchido e enviado com uma única decisão, porque todos os campos são perguntados ao mesmo tempo; no resto, uma decisão pode indicar até quatro passos. Os passos depois do primeiro só são dados enquanto a tela ainda mostra aquilo em que foram planejados. Enter conta como `send`: onde ele enviaria uma mensagem ou submeteria algo a alguém, o passo é recusado, a menos que `allowed_risks` tenha `send`. Um link com mais de seis palavras é quase sempre uma manchete; por isso, nesses casos, o modelo responde se o link é um comando. Um passo que abre outra aba no Chrome encerra a execução com o endereço dessa aba, também em `tab_opened`. Um passo só é dado uma segunda vez quando o modelo conclui que o objetivo precisa dele de novo, por exemplo um número de vezes ou para outro item. Caso contrário, a execução termina com `NEEDS_AGENT`, porque o passo pode ter funcionado sem mostrar nada: procure o efeito antes de repetir. Quando a execução termina completa e o último clique não mostrou efeito, `reason` avisa. Retorna `SUBTASK_COMPLETE`, `BLOCKED`, `NEEDS_INPUT`, `NEEDS_AGENT` ou `DRY_RUN` com a tela final em `screen`, e para após 45 s para você chamar de novo.
- As páginas do Chrome são lidas como linhas na ordem do documento: o texto como está, os controles como `[ref] papel "nome" = "valor"` com seu estado. `browser_open` e `browser_navigate` devolvem a página quando o texto dela para de crescer, o que pode ser bem antes do evento de carregamento, e as ações esperam as requisições que causaram e devolvem só as linhas que mudaram. Um controle mantém seu `ref` enquanto a página existir; se ele mudou nesse meio-tempo, a ação é recusada dizendo o que ele é agora. Um botão que só tem ícone aparece com o nome do ícone. Um link ou formulário que abriria outra aba é seguido na própria aba do mac-use, e uma aba aberta por um script é informada em `tab_opened`. `query` em qualquer uma delas traz só as linhas que combinam. De uma página longa, o fim é sempre mostrado, porque diálogos e mensagens costumam estar lá. Shadow DOM e elementos comuns que funcionam como botão são incluídos; o conteúdo de iframes não.
- `page` com `execute_javascript` espera promises, aceita `return` e `await` e devolve só o resultado, mais as linhas que mudaram quando o script alterou a página.

### Se o Chrome mostrar "Specified native messaging host not found"

O registro do host nativo está ausente ou não corresponde ao ID da extensão. Na pasta `mac-use`, execute novamente o comando de registro com o ID atual de `chrome://extensions`. Depois, clique no ícone da extensão para conectar. Confira se `.build/release/mac-use-mcp` continua no mesmo caminho e se a extensão está carregada no perfil do Chrome que você está usando.

### Privacidade e controle

A extensão do Chrome pode ler o texto das páginas e os valores dos formulários, exceto senhas. Ela pode clicar, preencher campos, digitar e rolar em abas que abriu. Ela nunca age em uma aba que não abriu. Ao selecionar uma aba automatizada, você retoma o controle; o agente só continua nela quando o trabalho não pode ir para uma nova aba em segundo plano e você não pediu para não ser interrompido. Quando `browser_close` é chamado ou a extensão se desconecta, ela tenta fechar somente as abas que criou e que ainda aparentam estar inativas e não terem sido selecionadas pelo usuário. O Chrome não torna atômicas a verificação de atividade e a remoção da aba; portanto, uma seleção que coincida com a remoção ainda pode resultar no fechamento. O conteúdo e as capturas das páginas ficam visíveis para a sessão do Distill, e as chamadas listadas em "Modelo de decisão primeiro" enviam partes dele ao OpenRouter. Não use essas ferramentas em páginas com informações que você não queira compartilhar com eles. A extensão solicita acesso a sites HTTP e HTTPS para poder operar nas páginas que você pedir para abrir.

### Agradecimentos

Obrigado a [shhivv](https://github.com/shhivv) e ao [arc-cua](https://github.com/shhivv/arc-cua), a inspiração para `run_subtask`, `set_value`, `menu_shortcut`, `allowed_risks`, `secret_inputs`, percepção por OCR, estabilização da interface e ids de elementos.
