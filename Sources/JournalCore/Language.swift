import Foundation

/// The language the app speaks to her. English phrases are the keys; a phrase with no translation stays English.
/// The journal itself (task kinds, labels, the guide for Claude) always stays in English.
public enum Language: String, CaseIterable, Sendable {
    case portuguese = "pt-BR"
    case english = "en"

    public static let `default` = Language.portuguese

    /// In its own language, so she can find hers whichever one is on.
    public var name: String {
        switch self {
        case .portuguese: "Português (Brasil)"
        case .english: "English"
        }
    }

    public var locale: Locale { Locale(identifier: rawValue) }

    public func callAsFunction(_ english: String) -> String {
        switch self {
        case .portuguese: Self.portuguesePhrases[english] ?? english
        case .english: english
        }
    }

    /// Fills each `%@` in order.
    public func callAsFunction(_ english: String, _ blanks: String...) -> String {
        String(format: self(english), locale: locale, arguments: blanks)
    }

    /// A suggested kind's name in this language; her own kinds read as she typed them.
    public func name(ofKind kind: String) -> String {
        switch self {
        case .portuguese: Self.portugueseKinds[kind]?.name ?? kind
        case .english: kind
        }
    }

    public func meaning(of kind: TaskKind) -> String {
        switch self {
        case .portuguese: Self.portugueseKinds[kind.name]?.meaning ?? kind.description
        case .english: kind.description
        }
    }

    static let portugueseKinds: [String: (name: String, meaning: String)] = [
        "design": ("design", "design visual, imagens, vídeo, layouts"),
        "content": ("conteúdo", "escrever ou editar posts, legendas, documentos, textos"),
        "planning": ("planejamento", "planos, calendários, briefings, decidir o que fazer"),
        "meeting": ("reunião", "uma chamada de vídeo ou reunião"),
        "communication": ("comunicação", "conversas e e-mails com pessoas"),
        "outreach": ("prospecção", "prospectar, vender, postar ou responder ao público"),
        "research": ("pesquisa", "ler, buscar, aprender para uma tarefa"),
        "admin": ("administrativo", "contas, ajustes e painéis de qualquer ferramenta, permissões, formulários, arquivos, pagamentos"),
        "building": ("tecnologia", "escrever código, ou dirigir agentes de código num terminal ou editor"),
        "leisure": ("lazer", "entretenimento, navegação pessoal"),
        "other": ("outro", "qualquer coisa que não cabe nos outros"),
    ]

    static let portuguesePhrases: [String: String] = [
        // Menu
        "Starting…": "Iniciando…",
        "Recording · %@ today": "Gravando · %@ hoje",
        "Recording · %@ today · %@": "Gravando · %@ hoje · %@",
        "1 moment": "1 momento",
        "%@ moments": "%@ momentos",
        "Paused": "Pausado",
        "Paused until %@": "Pausado até %@",
        "Resting while you're away": "Descansando enquanto você está fora",
        "Needs Screen Recording access": "Precisa de acesso à Gravação de Tela",
        "Can't capture right now": "Não consegue capturar agora",
        "Turn Screen Access Back On…": "Reativar o Acesso à Tela…",
        "Pause": "Pausar",
        "For 15 Minutes": "Por 15 minutos",
        "For 1 Hour": "Por 1 hora",
        "Until I Resume": "Até eu retomar",
        "Resume": "Retomar",
        "Forget Last 15 Minutes…": "Esquecer os últimos 15 minutos…",
        "Forget the last %@ minutes?": "Esquecer os últimos %@ minutos?",
        "This permanently deletes recent snapshots, text and screenshots from your journal.":
            "Isso apaga permanentemente fotos, textos e capturas recentes do seu diário.",
        "Forget": "Esquecer",
        "Note This Moment…": "Anotar este momento…",
        "Export WhatsApp Chat…": "Exportar conversa do WhatsApp…",
        "Your Week…": "Sua semana…",
        "Retry Last Dictation (%@)": "Tentar o último ditado de novo (%@)",
        "Discard Unsent Dictation": "Descartar ditado não enviado",
        "Recent Dictations": "Ditados recentes",
        "Settings…": "Ajustes…",
        "Quit Screen Journal": "Sair do Screen Journal",

        // Keep Awake
        "Keep Awake": "Manter acordado",
        "Keep Awake · %@": "Manter acordado · %@",
        "Awake · %@ left (until %@)": "Acordado · %@ restantes (até %@)",
        "30 Minutes": "30 minutos",
        "1 Hour": "1 hora",
        "2 Hours": "2 horas",
        "4 Hours": "4 horas",
        "8 Hours": "8 horas",
        "Extend +30 Minutes": "Estender +30 minutos",
        "Extend +1 Hour": "Estender +1 hora",
        "Extend +2 Hours": "Estender +2 horas",
        "Stop Keeping Awake": "Parar de manter acordado",
        "Status": "Status",
        "Idle": "Inativo",
        "%@ left (until %@)": "%@ restantes (até %@)",
        "Stop": "Parar",
        "Start 4 Hours": "Iniciar 4 horas",
        "Closed-lid protected": "Protegido com a tampa fechada",
        "Lid-open only": "Apenas com a tampa aberta",
        "Display": "Tela",
        "While Agents Work": "Enquanto os agentes trabalham",
        "Awake · %@ working": "Acordado · %@ trabalhando",
        "When the lid closes": "Ao fechar a tampa",
        "Low Power Mode": "Modo Pouca Energia",
        "Mute sound": "Silenciar o som",
        "Lock screen": "Bloquear a tela",
        "Pause apps": "Pausar apps",
        "None": "Nenhum",
        "Chosen apps": "Apps escolhidos",
        "All but chosen apps": "Todos menos os escolhidos",
        "Paused until the lid opens": "Pausados até abrir a tampa",
        "Keep running": "Continuam rodando",
        "Agents": "Agentes",
        "Stay awake while agents work": "Ficar acordado enquanto os agentes trabalham",
        "Agent commands": "Comandos dos agentes",
        "Terminals": "Terminais",
        "If Wi-Fi drops": "Se o Wi-Fi cair",
        "Phone hotspot": "Hotspot do celular",
        "Password": "Senha",
        "Saved": "Salva",
        "Remove": "Remover",
        "Return to Wi-Fi when back in range": "Voltar ao Wi-Fi quando estiver ao alcance",
        "Allow Location…": "Permitir Localização…",
        "Tell marked tmux panes to continue": "Mandar os painéis tmux marcados continuarem",
        "Closed %@": "Fechado %@",
        "battery %@%%": "bateria %@%%",
        "hotspot %@": "hotspot %@",
        "1 network drop": "1 queda de rede",
        "%@ network drops": "%@ quedas de rede",
        "%@ finished": "%@ terminou",
        "timer ended": "tempo esgotado",
        "stopped on low battery": "parou por bateria baixa",
        "stopped on heat": "parou por aquecimento",
        "Keep screen on and unlocked": "Manter a tela ligada e desbloqueada",
        "Holds the display awake so screen-driving agents don't hit the lock screen. macOS restores normal idle sleep when the session ends.":
            "Mantém a tela acordada para que agentes que controlam a tela não parem no bloqueio. O macOS restaura o repouso normal quando a sessão termina.",
        "Battery & Heat": "Bateria e temperatura",
        "Low Power Mode below %@%%": "Modo Pouca Energia abaixo de %@%%",
        "Low Power Mode on battery: Off": "Modo Pouca Energia na bateria: Desligado",
        "End session below %@%%": "Encerrar sessão abaixo de %@%%",
        "Battery end floor: Off": "Limite mínimo de bateria: Desligado",
        "Thermal protection": "Proteção térmica",
        "Turns on Low Power Mode when hot or on low battery, and ends the session before the battery runs dry or the Mac overheats.":
            "Ativa o Modo Pouca Energia quando aquecer ou a bateria baixar, e encerra a sessão antes da bateria acabar ou o Mac superaquecer.",
        "Closed-lid access": "Acesso com a tampa fechada",
        "Passwordless pmset": "pmset sem senha",
        "Ready": "Pronto",
        "Not configured": "Não configurado",
        "Copy Setup Command": "Copiar comando de configuração",
        "Recheck": "Verificar novamente",
        "Lets Screen Journal disable lid-close sleep safely via pmset and restore it automatically when the timer ends or the app quits.":
            "Permite que o Screen Journal desative o repouso com a tampa fechada via pmset com segurança e restaure automaticamente ao fim do tempo ou ao sair.",

        // Window titles
        "Welcome": "Boas-vindas",
        "How Screen Journal Works": "Como o Screen Journal funciona",
        "Your Week": "Sua semana",
        "Screen Journal Settings": "Ajustes do Screen Journal",
        "Note this moment": "Anotar este momento",

        // Settings
        "Take a snapshot every": "Tirar uma foto da tela a cada",
        "%@ seconds": "%@ segundos",
        "Keep the last %@ days": "Manter os últimos %@ dias",
        "Slim screenshots after 2 days": "Reduzir capturas após 2 dias",
        "Capture": "Captura",
        "Privacy": "Privacidade",
        "Excluded apps": "Apps excluídos",
        "Add App…": "Adicionar app…",
        "Private window keywords": "Palavras de janelas privadas",
        "e.g. bank name or portal, then press Return": "ex.: nome do banco ou portal, e pressione Return",
        "Excluded apps are blanked out and never captured. Any window whose title matches a keyword is skipped too.":
            "Apps excluídos ficam em branco e nunca são capturados. Qualquer janela cujo título contenha uma dessas palavras também é pulada.",
        "Press %@ in any app to note what's going on.": "Pressione %@ em qualquer app para anotar o que está acontecendo.",
        "Another app uses %@; note moments from the menu instead.": "Outro app já usa %@; anote momentos pelo menu.",
        "What you do": "O que você faz",
        "I do marketing for clients, so Instagram is usually work.": "Faço marketing para clientes, então Instagram geralmente é trabalho.",
        "Kinds of task": "Tipos de tarefa",
        "Add your own, then press Return": "Adicione um tipo seu e pressione Return",
        "Edit, then press Return": "Edite e pressione Return",
        "Delete %@": "Apagar %@",
        "Your work": "Seu trabalho",
        "Helps tell your work from the rest, and sort it. Pick only the kinds that fit your work: the fewer, the sharper the sorting. Anything that fits none goes under “other”. Point at a kind to see what it covers.":
            "Ajuda a separar seu trabalho do resto e a organizá-lo. Escolha só os tipos que combinam com o seu trabalho: quanto menos, mais precisa a organização. O que não couber em nenhum vai para “outro”. Aponte para um tipo para ver o que ele abrange.",
        "None picked yet, so every suggestion is used.": "Nenhum escolhido ainda, então todas as sugestões são usadas.",
        "Suggestions: click to add": "Sugestões: clique para adicionar",
        "Add %@": "Adicionar %@",
        "AI Gateway key": "Chave do AI Gateway",
        "Works": "Funciona",
        "Check": "Testar",
        "Disconnect": "Desconectar",
        "Save": "Salvar",
        "The gateway refused this key.": "O gateway recusou esta chave.",
        "Send screenshots too": "Enviar capturas de tela também",
        "Delete what's clearly not work": "Apagar o que claramente não é trabalho",
        "Sort again": "Classificar de novo",
        "Last 7 days": "Últimos 7 dias",
        "Every day": "Todos os dias",
        "Journal": "Diário",
        "Dictation": "Ditado",
        "General": "Geral",
        "AI": "IA",
        "Shortcut": "Atalho",
        "Off": "Desligado",
        "Right %@": "%@ da direita",
        "Write": "Escrever",
        "Edit": "Editar",
        "double-tap Right %@": "toque duas vezes no %@ da direita",
        "speak": "fale",
        "highlight": "selecione",
        "say how": "diga como",
        "Words": "Palavras",
        "Language": "Idioma",
        "Portuguese": "Português",
        "English": "Inglês",
        "Automatic": "Automático",
        "Add a name or term, then press Return": "Adicione um nome ou termo e pressione Return",
        "Accessibility": "Acessibilidade",
        "Microphone": "Microfone",
        "Automatic (avoids Bluetooth)": "Automático (evita Bluetooth)",
        "Allow…": "Permitir…",
        "Diagnostics": "Diagnóstico",
        "Last capture error": "Último erro de captura",
        "Last sort error": "Último erro de organização",
        "Support summary": "Resumo de suporte",
        "Copy Diagnostics": "Copiar diagnóstico",
        "Includes version, permissions, storage size and recent errors — never screen text or keys.":
            "Inclui versão, permissões, espaço usado e erros recentes — nunca textos da tela nem chaves.",

        // Dictation
        "Connect AI in Settings → General.": "Conecte a IA em Ajustes → Geral.",
        "Allow the microphone in Settings → Dictation.": "Permita o microfone em Ajustes → Ditado.",
        "Didn't catch that.": "Não entendi.",
        "Didn't hear anything. Check the microphone in Settings → Dictation.": "Não ouvi nada. Confira o microfone em Ajustes → Ditado.",
        "The gateway refused the AI key.": "O gateway recusou a chave da IA.",
        "No internet connection.": "Sem conexão com a internet.",
        "Couldn't transcribe. Try again.": "Não deu para transcrever. Tente de novo.",
        "Couldn't polish. Try again.": "Não deu para melhorar. Tente de novo.",
        "Highlight the text first.": "Selecione o texto primeiro.",
        "Allow Accessibility in Settings → Dictation.": "Permita a Acessibilidade em Ajustes → Ditado.",
        "Polish for WhatsApp": "Melhorar para o WhatsApp",
        "Retry from the menu bar.": "Tente de novo pela barra de menus.",
        "Retry Last Dictation": "Tentar o último ditado de novo",
        "Copied — press ⌘V.": "Copiado — pressione ⌘V.",
        "Delete": "Apagar",
        "No microphone.": "Nenhum microfone.",
        "How It Works": "Como funciona",
        "Open Journal Folder": "Abrir pasta do diário",
        "Prompt for your agent": "Prompt para o seu agente",
        "Check for Updates": "Buscar atualizações",
        "Check for Updates…": "Buscar atualizações…",

        // Your week
        "%@ tracked": "%@ registrados",
        "Nothing tracked": "Nada registrado",
        "The week before": "Semana anterior",
        "The week after": "Semana seguinte",
        "Nothing sorted yet this week. Once your sessions are sorted, you'll see here where your time went.":
            "Nada organizado ainda nesta semana. Quando suas sessões forem organizadas, você verá aqui para onde foi seu tempo.",
        "Screen Journal wasn't recording these days.": "O Screen Journal não estava gravando nesses dias.",
        "Not sorted yet: %@. It shows up here once it's sorted.": "Ainda não organizado: %@. Aparece aqui quando for organizado.",
        "Where Claude could help most": "Onde o Claude mais poderia ajudar",
        "Claude could probably take over": "O Claude provavelmente poderia assumir",
        "The rest": "O resto",
        "See the screenshots": "Ver as capturas",
        "Click a task to see its screenshots": "Clique numa tarefa para ver as capturas",
        "All tasks": "Todas as tarefas",
        "All": "Tudo",
        "Claude could take over": "O Claude poderia assumir",
        "%@ sessions · %@": "%@ sessões · %@",
        "Nothing here with these filters.": "Nada aqui com esses filtros.",
        "No screenshot kept": "Captura não guardada",
        "Open it larger": "Abrir maior",
        "Task": "Tarefa",
        "Show": "Mostrar",
        "%@: %@, of which Claude could probably take over %@": "%@: %@, dos quais o Claude provavelmente poderia assumir %@",
        "Sorting sessions…": "Organizando sessões…",
        "Sorting paused: %@": "Organização pausada: %@",
        "Sort Now": "Organizar agora",
        "Change Task": "Mudar tarefa",
        "Mark as Personal": "Marcar como pessoal",
        "Exclude %@": "Excluir %@",
        "Forget This Session": "Esquecer esta sessão",

        // Note
        "What's going on right now?": "O que está acontecendo agora?",
        "e.g. copying invoices into the spreadsheet again": "ex.: copiando notas fiscais para a planilha de novo",
        "Cancel": "Cancelar",
        "Save Note": "Salvar nota",

        // Guide
        "Back": "Voltar",
        "Next": "Próximo",
        "Done": "Pronto",
        "Copy": "Copiar",
        "Copied": "Copiado",
        "What Screen Journal does": "O que o Screen Journal faz",
        "Every 10 seconds it looks at your screen and saves a snapshot, but only if something changed.":
            "A cada 10 segundos ele olha sua tela e salva uma foto, mas só se algo mudou.",
        "It reads the text on screen and notes which app and window you're in.":
            "Ele lê o texto na tela e anota em qual app e janela você está.",
        "Everything stays in the ScreenJournal folder on this Mac. Only when AI categorization is connected are short excerpts sent, to sort your sessions.":
            "Tudo fica na pasta ScreenJournal deste Mac. Só quando a categorização por IA está conectada, trechos curtos são enviados para organizar suas sessões.",
        "The menu bar icon": "O ícone na barra de menus",
        "Aperture: journaling.": "Obturador: registrando.",
        "Moon: resting while you're away or the screen is locked.": "Lua: descansando enquanto você está fora ou a tela está bloqueada.",
        "Pause: you paused it.": "Pausa: você pausou.",
        "Warning: it needs your help. Click it and choose Turn Screen Access Back On.":
            "Alerta: ele precisa da sua ajuda. Clique e escolha Reativar o Acesso à Tela.",
        "Pause any time": "Pause quando quiser",
        "Menu → Pause → 15 minutes, 1 hour, or until you resume.": "Menu → Pausar → 15 minutos, 1 hora ou até você retomar.",
        "Use it for anything private: personal chats, health, shopping, surprises 🎁.":
            "Use para qualquer coisa privada: conversas pessoais, saúde, compras, surpresas 🎁.",
        "Timed pauses resume by themselves. Otherwise choose Resume.": "Pausas com tempo retomam sozinhas. Senão, escolha Retomar.",
        "Leave a note": "Deixe uma nota",
        "When something feels tedious or repetitive, press ⌥Space in any app.":
            "Quando algo parecer chato ou repetitivo, pressione ⌥Space em qualquer app.",
        "A few words is plenty: \"copying orders into the sheet again\".": "Poucas palavras bastam: \"copiando pedidos para a planilha de novo\".",
        "Notes are the most useful clue Claude gets. Ten notes in a week beats none.":
            "As notas são a pista mais útil que o Claude recebe. Dez notas numa semana valem mais que nenhuma.",
        "What's never saved": "O que nunca é salvo",
        "Password managers are blanked out, and nothing is saved while one is in front.":
            "Gerenciadores de senhas ficam em branco, e nada é salvo enquanto um deles está na frente.",
        "Nothing is saved while the screen is locked or you've been away for 2 minutes.":
            "Nada é salvo enquanto a tela está bloqueada ou quando você fica 2 minutos fora.",
        "Days older than 30 are deleted automatically. You can change that in Settings.":
            "Dias com mais de 30 dias são apagados automaticamente. Você pode mudar isso nos Ajustes.",
        "After a week: ask Claude": "Depois de uma semana: pergunte ao Claude",
        "Open Terminal, paste the line below, and press Return.": "Abra o Terminal, cole a linha abaixo e pressione Return.",
        "Then type: find what I should automate.": "Depois digite: descubra o que eu deveria automatizar.",
        "Claude reads your journal, suggests automations, and can build the ones you pick.":
            "O Claude lê seu diário, sugere automações e pode criar as que você escolher.",
        "If something seems off": "Se algo parecer estranho",
        "macOS sometimes asks again for screen permission. Just allow it.": "Às vezes o macOS pede de novo a permissão de tela. É só permitir.",
        "Updates install by themselves. Settings → General → Check for Updates if you're curious.":
            "As atualizações se instalam sozinhas. Ajustes → Geral → Buscar atualizações, se tiver curiosidade.",
        "Settings → Open Journal Folder shows everything that was saved.": "Ajustes → Abrir pasta do diário mostra tudo o que foi salvo.",
        "Still stuck? Ask Filippo. 💌": "Ainda com dúvida? Pergunte ao Filippo. 💌",

        // WhatsApp export
        "Export WhatsApp chat": "Exportar conversa do WhatsApp",
        "Left ⌘ in WhatsApp": "⌘ da esquerda no WhatsApp",
        "Chat": "Conversa",
        "Clear search": "Limpar busca",
        "Paste & find": "Colar e buscar",
        "Jump to date": "Ir para a data",
        "Other media": "Outras mídias",
        "Voice notes": "Áudios",
        "%@ of media": "%@ de mídia",
        "%@ unavailable": "%@ indisponíveis",
        "Message range": "Intervalo de mensagens",
        "Last messages": "Últimas mensagens",
        "Search messages…": "Buscar mensagens…",
        "From": "De",
        "To": "Até",
        "Choose a starting message": "Escolha a mensagem inicial",
        "Latest message": "Mensagem mais recente",
        "Refresh messages and clear range": "Atualizar mensagens e limpar seleção",
        "No messages found": "Nenhuma mensagem encontrada",
        "1 message": "1 mensagem",
        "%@ messages": "%@ mensagens",
        "Messages changed. Refresh and select again.": "As mensagens mudaram. Atualize e selecione novamente.",
        "Search chats…": "Buscar conversas…",
        "Last": "Últimas",
        "messages": "mensagens",
        "Transcribe voice notes": "Transcrever áudios",
        "Export": "Exportar",
        "Saving…": "Salvando…",
        "Transcribing voice notes (%@/%@)…": "Transcrevendo áudios (%@/%@)…",
        "Export cancelled.": "Exportação cancelada.",
        "Saved. %@ media files were never downloaded to this Mac and are marked omitted.":
            "Salvo. %@ arquivos de mídia nunca foram baixados neste Mac e aparecem como omitidos.",
        "%@ voice notes couldn't be transcribed.": "%@ áudios não puderam ser transcritos.",
        "WhatsApp for Mac isn't set up on this Mac.": "O WhatsApp para Mac não está configurado neste Mac.",
        "Can't read WhatsApp's messages: %@": "Não foi possível ler as mensagens do WhatsApp: %@",
        "Couldn't save the zip: %@": "Não foi possível salvar o zip: %@",

        // Onboarding
        "Hi! Let's learn how you work": "Oi! Vamos entender como você trabalha",
        "Screen Journal quietly takes a snapshot of your screen every few seconds, but only when something changed. Everything stays on this Mac. After a week or two, Claude can read it and suggest ways to automate the boring parts.":
            "O Screen Journal tira uma foto da sua tela a cada poucos segundos, em silêncio, mas só quando algo mudou. Tudo fica neste Mac. Depois de uma ou duas semanas, o Claude pode ler e sugerir formas de automatizar as partes chatas.",
        "Get Started": "Começar",
        "Allow screen snapshots": "Permitir fotos da tela",
        "macOS will ask you to turn on Screen Journal under **Screen & System Audio Recording**. Flip the switch, then come back here.":
            "O macOS vai pedir para você ativar o Screen Journal em **Gravação de Tela e Áudio do Sistema**. Ative a chave e volte aqui.",
        "Access granted": "Acesso permitido",
        "Open System Settings": "Abrir Ajustes do Sistema",
        "Open System Settings Again": "Abrir Ajustes do Sistema de novo",
        "Already switched it on? Restart Screen Journal": "Já ativou? Reiniciar o Screen Journal",
        "Know which chat and which page": "Saber qual conversa e qual página",
        "Turn on Screen Journal under **Accessibility**, so the journal also notes which chat, website or folder is open.":
            "Ative o Screen Journal em **Acessibilidade**, para o diário anotar também qual conversa, site ou pasta está aberto.",
        "Turned on": "Ativado",
        "Skip for Now": "Pular por enquanto",
        "You're all set": "Tudo pronto",
        "Look for the little aperture in your menu bar. Press ⌥Space in any app to jot down what's going on, especially when something feels tedious. It starts by itself when you log in; pause it from the menu any time.":
            "Procure o pequeno obturador na barra de menus. Pressione ⌥Space em qualquer app para anotar o que está acontecendo, principalmente quando algo parecer chato. Ele abre sozinho quando você liga o Mac; pause pelo menu quando quiser.",
        "macOS didn't let it open at login: move the app to Applications and open it again.":
            "O macOS não deixou ele abrir sozinho: mova o app para Aplicativos e abra de novo.",
        "Start Journaling": "Começar o diário",

        // Meetings & People
        "Meetings": "Reuniões",
        "Meetings…": "Reuniões…",
        "Record Meeting": "Gravar reunião",
        "Import Meeting…": "Importar reunião…",
        "Stop Recording · %@": "Parar gravação · %@",
        "%@ · Resume": "%@ · Retomar",
        "Looks like you're in a meeting in %@. Record it?": "Parece que você está em uma reunião no %@. Gravar?",
        "Record": "Gravar",
        "Not now": "Agora não",
        "Don't ask for this app": "Não perguntar para este app",
        "Still in a meeting?": "Ainda em reunião?",
        "Keep Recording": "Continuar gravando",
        "Stop & Process": "Parar e processar",
        "Search meetings…": "Buscar reuniões…",
        "All people": "Todas as pessoas",
        "No meetings yet": "Nenhuma reunião ainda",
        "Start a call in Meet, Zoom, Teams or FaceTime, click Record Meeting, or drop a recording here.":
            "Entre em uma chamada no Meet, Zoom, Teams ou FaceTime, clique em Gravar reunião ou solte uma gravação aqui.",
        "Summary": "Resumo",
        "Transcript": "Transcrição",
        "Speakers": "Participantes",
        "You": "Você",
        "Person %@": "Pessoa %@",
        "TL;DR": "Resumo rápido",
        "Decisions": "Decisões",
        "Action Items": "Próximos passos",
        "Key Topics": "Assuntos principais",
        "Open Questions": "Questões em aberto",
        "Transcribing…": "Transcrevendo…",
        "Matching voices…": "Identificando vozes…",
        "Writing notes…": "Escrevendo notas…",
        "Processing failed": "Falha ao processar",
        "Retry": "Tentar novamente",
        "Re-analyze": "Reanalisar",
        "Re-analyze with custom focus": "Reanalisar com foco personalizado",
        "e.g. Focus on pricing objections and timeline commitments": "ex.: Foque nas objeções de preço e prazos combinados",
        "Copy Notes": "Copiar notas",
        "Copy Transcript": "Copiar transcrição",
        "Open Folder": "Abrir pasta",
        "Delete Meeting": "Apagar reunião",
        "Delete this meeting?": "Apagar esta reunião?",
        "This permanently removes the recording, transcript, and notes for this meeting.":
            "Isso remove permanentemente o áudio, a transcrição e as notas desta reunião.",
        "People": "Pessoas",
        "Manage People…": "Gerenciar pessoas…",
        "Search or add a person…": "Buscar ou adicionar pessoa…",
        "Add \"%@\"": "Adicionar \"%@\"",
        "Just this meeting": "Só nesta reunião",
        "Merge with…": "Mesclar com…",
        "Play voice sample": "Ouvir trecho da voz",
        "Suggested: %@": "Sugestão: %@",
        "Confirm %@": "Confirmar %@",
        "Role (optional)": "Cargo (opcional)",
        "Aliases": "Apelidos",
        "Voice sample saved": "Amostra de voz salva",
        "Remove voice sample": "Remover amostra de voz",
        "Detect meetings automatically": "Detectar reuniões automaticamente",
        "Keep meeting audio for": "Manter áudio das reuniões por",
        "30 days": "30 dias",
        "Forever": "Para sempre",
        "Muted apps": "Apps silenciados",
        "Ask again": "Voltar a perguntar",
        "Meeting Settings": "Ajustes de reuniões",
        "Transcription language": "Idioma da transcrição",
        "System Default": "Padrão do sistema",
        "Re-transcribe in": "Retranscrever em",
        "Show & Tell": "Mostrar e contar",
        "Finish Show & Tell": "Concluir Mostrar e contar",
        "Mark": "Marcar",
        "Pin": "Apontar",
        "hold": "segure",
        "drag": "arraste",
        "click": "clique",
        "Start": "Iniciar",
        "Recent": "Recentes",
        "1 frame": "1 quadro",
        "%@ frames": "%@ quadros",
        "Show in Finder": "Mostrar no Finder",
        "Screen Recording": "Gravação de tela",
        "Another app uses %@.": "Outro app usa %@.",
        "Couldn't save. Try again.": "Não deu para salvar. Tente de novo.",
        "Allow Screen Recording in Settings → Show & Tell.": "Permita a gravação de tela em Ajustes → Mostrar e contar.",
        "Allow the microphone in Settings → Show & Tell.": "Permita o microfone em Ajustes → Mostrar e contar.",
        "Retry in Settings → Show & Tell.": "Tente de novo em Ajustes → Mostrar e contar.",
    ]
}
