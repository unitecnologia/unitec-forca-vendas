import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../api/api_client.dart';
import '../app_state.dart';
import '../db/local_db.dart';
import '../documents/pedido_document_actions.dart';
import '../fv_carteira.dart';
import '../sync/sync_service.dart';
import '../ui/brand.dart';
import '../ui/barcode_scan.dart';
import '../ui/cliente_credito_check.dart';
import '../ui/credito_alert_dialog.dart';
import '../ui/cliente_busca.dart';
import '../ui/format.dart';
import '../ui/gps_obrigatorio.dart';
import '../ui/pedido_envio_dialog.dart';
import '../ui/produto_busca.dart';
import '../ui/produto_list_card.dart';
import '../ui/produto_foto_viewer.dart';
import '../ui/tab_preco_sheet.dart';
import '../ui/uppercase_input.dart';
import '../payment/prazo_financeiro.dart';
import '../pricing/item_desconto.dart';
import '../pricing/product_preco.dart';
import 'pix_qr_screen.dart';

class _ItemPedido {
  _ItemPedido({
    required this.productId,
    required this.descricao,
    required this.quantidade,
    required this.precoUnitario,
    double desconto = 0,
    double? descontoPercentual,
    double? descontoUnitario,
    bool descontoLinhaFixa = false,
    this.priceTableId,
    this.tabelaNivel,
    this.precoOriginal,
  })  : _descontoValor = desconto,
        _descontoPercentual = descontoPercentual,
        _descontoUnitario = (descontoUnitario != null && descontoUnitario > 0) ? descontoUnitario : null,
        _descontoLinhaFixa = descontoLinhaFixa && !(descontoUnitario != null && descontoUnitario > 0);

  final int productId;
  final String descricao;
  double quantidade;
  final double precoUnitario;

  /// Preço de catálogo/tabela antes da edição manual (auditoria / sync).
  final double? precoOriginal;

  /// Tab. Preço escolhida no lançamento (somente com usa_tab_preco).
  final int? priceTableId;
  final String? tabelaNivel;

  double? _descontoPercentual;
  double _descontoValor;

  /// R$ por unidade. Nulo no modo % , no modo linha e em pedidos antigos.
  double? _descontoUnitario;

  /// R$ informado é o total da linha e não muda com a quantidade.
  bool _descontoLinhaFixa;

  double get bruto => quantidade * precoUnitario;

  bool get descontoEmReais => _descontoUnitario != null && _descontoUnitario! > 0;

  bool get descontoLinhaFixa => _descontoLinhaFixa && !descontoEmReais && _descontoPercentual == null;

  double? get descontoPercentual => _descontoPercentual;

  double? get descontoUnitario => _descontoUnitario;

  double get desconto => descontoEfetivo(
        quantidade: quantidade,
        precoUnitario: precoUnitario,
        descontoPercentual: _descontoPercentual,
        descontoUnitario: _descontoUnitario,
        descontoValorLegado: _descontoValor,
      );

  double get descontoPercentualExibicao {
    if (_descontoPercentual != null) return _descontoPercentual!;
    if (bruto <= 0) return 0;
    return desconto / bruto * 100;
  }

  /// Modo % e modo linha: total da linha. Modo R$ por unidade: valor por unidade.
  double get descontoValorExibicao {
    if (descontoEmReais) return _descontoUnitario!;
    return desconto;
  }

  void aplicarDescontoPercentual(double pct) {
    final p = pct.clamp(0.0, 100.0).toDouble();
    _descontoPercentual = p > 0 ? p : null;
    _descontoUnitario = null;
    _descontoLinhaFixa = false;
    if (p <= 0) _descontoValor = 0;
  }

  void aplicarDescontoValor(double valor) {
    _descontoPercentual = null;
    _descontoValor = 0;
    _descontoLinhaFixa = false;
    _descontoUnitario = valor > 0 ? dinheiroCentavos(valor) : null;
  }

  double get total => bruto - desconto;

  Map<String, dynamic> toJson() => mapaItemPedido(
        productId: productId,
        descricao: descricao,
        quantidade: quantidade,
        precoUnitario: precoUnitario,
        descontoPercentual: _descontoPercentual,
        descontoUnitario: _descontoUnitario,
        descontoValorLegado: _descontoValor,
        descontoLinhaFixa: descontoLinhaFixa,
        priceTableId: priceTableId,
        tabelaNivel: tabelaNivel,
        precoOriginal: precoOriginal,
      );
}

class NovoPedidoScreen extends StatefulWidget {
  const NovoPedidoScreen({
    super.key,
    this.clienteInicial,
    this.tipoInicial = 'pedido',
    this.documentoUuid,
    this.converterParaPedido = false,
    this.somenteLeitura = false,
    this.reabrindo = false,
  });

  /// Cliente pré-selecionado (ex.: ao iniciar o pedido pela tela de Clientes).
  final Map<String, dynamic>? clienteInicial;

  /// Tipo do documento: 'pedido' (vai para o Monitor de Vendas e baixa estoque
  /// ao faturar) ou 'orcamento' (vai para Orçamentos recebidos, sem baixa).
  final String tipoInicial;

  /// UUID de orçamento/pedido local (outbox ou cache) para reabrir.
  final String? documentoUuid;

  /// Se true, abre o documento como pedido (conversão de orçamento).
  final bool converterParaPedido;

  /// Abre o documento completo só para consulta (sem alterar/salvar).
  final bool somenteLeitura;

  /// Reabertura de pedido já enviado (mesmo UUID/DAV; push com reabertura:true).
  final bool reabrindo;

  @override
  State<NovoPedidoScreen> createState() => _NovoPedidoScreenState();
}

class _NovoPedidoScreenState extends State<NovoPedidoScreen>
    with SingleTickerProviderStateMixin {
  final _db = LocalDb.instance;

  late final TabController _tabController;

  bool get _somenteLeitura => widget.somenteLeitura;

  Map<String, dynamic>? _cliente;
  final List<_ItemPedido> _itens = [];
  final _obs = TextEditingController();
  final _condicao = TextEditingController();
  final _frete = TextEditingController(text: '0,00');
  final _descPct = TextEditingController(text: '0,00');
  final _descValor = TextEditingController(text: '0,00');

  late String _tipo = widget.tipoInicial;
  String? _orcamentoOrigemUuid;
  String? _orcamentoOrigemNumero;
  String? _numeroPreservado;
  String? _numeroPedidoPreservado;
  /// Data de abertura original (reabertura não muda a data do pedido na lista).
  String? _criadoEmOriginal;
  /// Pix já pago neste pedido (reabertura): não gera nova cobrança e o total não pode mudar.
  int? _pixCobrancaIdPago;
  double? _pixValorPago;

  bool get _temPixPago => _reabrindo && _pixValorPago != null;

  bool get _reabrindo =>
      widget.reabrindo &&
      widget.documentoUuid != null &&
      widget.documentoUuid!.trim().isNotEmpty;

  // Forma de pagamento e prazo vêm sincronizados do ERP (flag "Disponível Mobile").
  List<Map<String, dynamic>> _formas = [];
  int? _formaId;
  String _forma = '';
  List<Map<String, dynamic>> _tabelas = [];
  int? _tabelaPrazoId;
  String? _tabelaDias;

  Map<String, dynamic>? _listaPreco;
  List<Map<String, dynamic>> _listasPreco = [];
  int? _vendedorTabelaId;
  List<Map<String, dynamic>> _transportadoras = [];
  int? _transportadoraId;
  bool _salvando = false;
  /// UUID estável do rascunho: nasce ao abrir a tela e é reutilizado em
  /// Salvar / Pix / retry. Evita pedidos duplicados por toques múltiplos.
  String _pedidoUuid = const Uuid().v4();
  bool _sincDesconto = false;
  bool _creditoLiberado = false;
  ClienteCreditoAlerta? _creditoAlerta;
  /// true se o vendedor alterou a lista manualmente (não sobrescrever até trocar cliente).
  bool _listaPrecoManual = false;
  SyncService? _sync;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    // Atualiza a tela ao trocar de aba para mostrar a barra só no Resumo.
    _tabController.addListener(() {
      if (!_tabController.indexIsChanging) setState(() {});
    });
    _cliente = widget.clienteInicial;
    _init();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _sync = context.read<AppState>().sync;
      _sync!.addListener(_onSyncChanged);
    });
  }

  void _onSyncChanged() {
    if (_sync?.status != SyncStatus.ok) return;
    _carregarTransportadoras();
  }

  Future<void> _init() async {
    await _carregarListasPreco();
    await _carregarFormas();
    await _carregarTransportadoras();
    if (widget.documentoUuid != null && widget.documentoUuid!.isNotEmpty) {
      await _carregarDocumento(widget.documentoUuid!);
    } else if (_cliente != null && mounted) {
      await _enrichClienteAberto();
      if (!mounted) return;
      setState(() {
        _preselecionarDoCliente();
        _aplicarListaPrecoPreferida(forcar: true);
      });
    }
  }

  /// Garante totais financeiros no mapa do cliente (quando veio sem a busca do sheet).
  Future<void> _enrichClienteAberto() async {
    final c = _cliente;
    if (c == null) return;
    if (c.containsKey('total_aberto') && c.containsKey('total_vencido')) return;
    final id = (c['id'] as num?)?.toInt();
    if (id == null) return;
    final hoje = DateTime.now();
    final hojeStr =
        '${hoje.year.toString().padLeft(4, '0')}-${hoje.month.toString().padLeft(2, '0')}-${hoje.day.toString().padLeft(2, '0')}';
    final rows = await _db.query(
      'SELECT '
      'COALESCE(SUM(CASE WHEN saldo > 0 THEN saldo ELSE 0 END), 0) AS total_aberto, '
      'COALESCE(SUM(CASE WHEN saldo > 0 AND vencimento < ? THEN saldo ELSE 0 END), 0) AS total_vencido '
      'FROM financeiro WHERE cliente_id = ?',
      [hojeStr, id],
    );
    final aberto = (rows.isNotEmpty ? (rows.first['total_aberto'] as num?)?.toDouble() : null) ?? 0;
    final vencido = (rows.isNotEmpty ? (rows.first['total_vencido'] as num?)?.toDouble() : null) ?? 0;
    _cliente = {...c, 'total_aberto': aberto, 'total_vencido': vencido};
  }

  Future<void> _carregarDocumento(String uuid) async {
    // Reabertura parte do pedido como está no ERP (cópia do lock/pull); os demais usos
    // (ver, converter orçamento) seguem pela fila local, como antes.
    final doc = widget.reabrindo
        ? await _db.orderForReabertura(uuid)
        : await _db.orderForPdf(uuid);
    if (!mounted) return;
    if (doc == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Não foi possível abrir este orçamento. Sincronize e tente de novo.')),
      );
      return;
    }

    final clienteId = _asInt(doc['cliente_id']);
    Map<String, dynamic>? cliente;
    if (clienteId != null) {
      final rows = await _db.query(
        "SELECT c.*, "
        "COALESCE((SELECT SUM(f.saldo) FROM financeiro f "
        "  WHERE f.cliente_id = c.id AND f.saldo > 0), 0) AS total_aberto, "
        "COALESCE((SELECT SUM(f.saldo) FROM financeiro f "
        "  WHERE f.cliente_id = c.id AND f.saldo > 0 AND f.vencimento < date('now','localtime')), 0) AS total_vencido "
        'FROM customers c WHERE c.id = ? LIMIT 1',
        [clienteId],
      );
      if (rows.isNotEmpty) cliente = rows.first;
    }

    final itens = <_ItemPedido>[];
    try {
      final decoded = jsonDecode((doc['itens_json'] ?? '[]').toString());
      if (decoded is List) {
        for (final raw in decoded) {
          if (raw is! Map) continue;
          final m = Map<String, dynamic>.from(raw);
          final pid = _asInt(m['product_id']);
          if (pid == null) continue;
          final unitRaw = (m['desconto_unitario'] as num?)?.toDouble();
          final modoLinha = m['desconto_reais_modo']?.toString() == descontoReaisModoLinha;
          final nivel = (m['tabela_nivel'] ?? m['nivel'] ?? '').toString().trim();
          itens.add(_ItemPedido(
            productId: pid,
            descricao: (m['descricao'] ?? '').toString(),
            quantidade: (m['quantidade'] as num?)?.toDouble() ?? 1,
            precoUnitario: (m['preco_unitario'] as num?)?.toDouble() ?? 0,
            desconto: (m['desconto'] as num?)?.toDouble() ?? 0,
            descontoUnitario: unitRaw != null && unitRaw > 0 ? unitRaw : null,
            descontoLinhaFixa: modoLinha,
            priceTableId: _asInt(m['price_table_id']),
            tabelaNivel: nivel.isNotEmpty ? nivel.toLowerCase() : null,
            precoOriginal: (m['preco_original'] as num?)?.toDouble(),
          ));
        }
      }
    } catch (_) {}

    Map<String, dynamic> extra = {};
    try {
      final decoded = jsonDecode((doc['extra_json'] ?? '{}').toString());
      if (decoded is Map) extra = Map<String, dynamic>.from(decoded);
    } catch (_) {}

    final converter = widget.converterParaPedido;
    final tipoDoc = (doc['tipo'] ?? '').toString();
    if (converter || tipoDoc == 'orcamento') {
      _orcamentoOrigemUuid = uuid;
      final numOrc = (doc['numero'] ?? '').toString();
      _orcamentoOrigemNumero = numOrc.isNotEmpty ? numOrc : null;
    }
    // Reabrir o mesmo documento: reutiliza o UUID. Converter orçamento→pedido:
    // mantém o UUID novo gerado ao abrir a tela (pedido distinto no ERP).
    if (!converter) {
      _pedidoUuid = uuid;
    }

    if (_reabrindo || (!converter && (doc['tipo'] ?? '').toString() == 'pedido')) {
      final nDav = (doc['numero'] ?? '').toString().trim();
      final nPed = (doc['numero_pedido'] ?? '').toString().trim();
      _numeroPreservado = nDav.isNotEmpty ? nDav : null;
      _numeroPedidoPreservado = nPed.isNotEmpty ? nPed : null;
      final criado = (doc['created_at'] ?? '').toString().trim();
      _criadoEmOriginal = criado.isNotEmpty ? criado : null;
    }

    // Pix pago no pedido original (resposta do bloqueio / edição anterior): preservado na reabertura.
    if (_reabrindo && extra['pix_pago'] == true) {
      _pixCobrancaIdPago = _asInt(extra['pix_cobranca_id']);
      _pixValorPago = (extra['pix_valor'] as num?)?.toDouble() ??
          (doc['total'] as num?)?.toDouble();
    }

    final frete = (extra['frete'] as num?)?.toDouble() ?? 0;
    final condicao = (extra['condicao_pagamento'] ?? '').toString();
    final descPedido = (doc['desconto_valor'] as num?)?.toDouble() ?? 0;
    final pctExtra = (extra['percentual_desconto'] as num?)?.toDouble();
    final obs = (doc['observacoes'] ?? '').toString();

    setState(() {
      _tipo = converter ? 'pedido' : (tipoDoc.isNotEmpty ? tipoDoc : widget.tipoInicial);
      _cliente = cliente;
      _itens
        ..clear()
        ..addAll(itens);
      _obs.text = obs;
      _descValor.text = _fmtInput(descPedido);
      if (pctExtra != null && pctExtra > 0) {
        _descPct.text = _fmtInput(pctExtra);
      } else {
        final base = _itens.fold(0.0, (s, i) => s + i.total);
        final pct = base > 0 ? (descPedido / base * 100) : 0.0;
        _descPct.text = _fmtInput(pct);
      }
      _frete.text = _fmtInput(frete);
      _condicao.text = condicao;

      // Prazo já negociado no documento — não sobrescrever pelo da forma.
      final prazoNegociadoCondicao = condicao.trim();
      final prazoNegociadoDias =
          (extra['tabela_prazo_dias'] ?? '').toString().trim();
      final tidExtra = _asInt(extra['tabela_prazo_id']);
      final temPrazoNegociado = prazoNegociadoCondicao.isNotEmpty ||
          prazoNegociadoDias.isNotEmpty ||
          tidExtra != null;

      _transportadoraId = _asInt(extra['transportadora_id']);
      if (_cliente != null) {
        _preselecionarDoCliente();
      }

      // Dados do orçamento/pedido prevalecem sobre o padrão do cliente.
      final formaId = _asInt(extra['forma_pagamento_id']);
      if (formaId != null && _formaById(formaId) != null) {
        _aplicarForma(formaId, preservarPrazoNegociado: true);
      }

      if (prazoNegociadoCondicao.isNotEmpty) {
        _condicao.text = prazoNegociadoCondicao;
      }
      if (tidExtra != null) {
        _tabelaPrazoId = tidExtra;
        _tabelaDias = prazoNegociadoDias.isNotEmpty
            ? prazoNegociadoDias
            : _tabelaById(tidExtra)?['dias']?.toString();
        if (prazoNegociadoCondicao.isEmpty) _condicao.clear();
      } else if (prazoNegociadoDias.isNotEmpty) {
        _tabelaPrazoId = null;
        _tabelaDias = prazoNegociadoDias;
        if (prazoNegociadoCondicao.isEmpty) _condicao.clear();
      } else if (!temPrazoNegociado) {
        // Payload sem prazo: espelha o ERP (usa prazo financeiro da forma).
        _aplicarPrazoFinanceiroDaForma();
      }

      final priceTableId = _asInt(extra['price_table_id']);
      final lista = _listaPrecoById(priceTableId);
      if (lista != null) {
        _listaPreco = lista;
        _listaPrecoManual = true;
      } else if (_cliente != null) {
        _aplicarListaPrecoPreferida(forcar: true);
      }
    });
  }

  Future<void> _carregarTransportadoras() async {
    try {
      await _db.ensureTransportadorasTable();
      final rows = await _db.query(
        'SELECT * FROM transportadoras WHERE COALESCE(ativo, 1) = 1 '
        'ORDER BY CAST(codigo AS INTEGER), nome',
      );
      if (!mounted) return;
      setState(() {
        _transportadoras = rows;
        if (_transportadoraId != null &&
            !_transportadoras.any((t) => _asInt(t['id']) == _transportadoraId)) {
          _transportadoraId = null;
        }
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _transportadoras = []);
    }
  }

  int? _asInt(dynamic v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString());
  }

  @override
  void dispose() {
    _sync?.removeListener(_onSyncChanged);
    _tabController.dispose();
    _obs.dispose();
    _condicao.dispose();
    _frete.dispose();
    _descPct.dispose();
    _descValor.dispose();
    super.dispose();
  }

  Future<void> _carregarListasPreco() async {
    final rows = await _db.query(
      'SELECT * FROM price_tables WHERE ativo = 1 '
      'ORDER BY CAST(codigo AS INTEGER), descricao',
    );
    if (!mounted) return;

    final config = context.read<AppState>().config;
    var vendedorTid = config.tabelaVendaId;
    if (vendedorTid == null && config.vendedorId != null) {
      final vs = await _db.query(
        'SELECT tabela_venda_id FROM vendedores WHERE id = ? LIMIT 1',
        [config.vendedorId],
      );
      if (vs.isNotEmpty) {
        vendedorTid = _asInt(vs.first['tabela_venda_id']);
      }
    }

    if (!mounted) return;
    setState(() {
      _listasPreco = rows;
      _vendedorTabelaId = vendedorTid;
      // Ao abrir o pedido: sempre a tabela padrão do vendedor (não a 1ª da lista).
      _listaPrecoManual = false;
      _aplicarListaPrecoPreferida(forcar: true);
    });
  }

  Map<String, dynamic>? _listaPrecoById(int? id) {
    if (id == null) return null;
    for (final r in _listasPreco) {
      if (r['id'] == id || _asInt(r['id']) == id) return r;
    }
    return null;
  }

  Map<String, dynamic>? _listaPadraoVendedor() {
    final config = context.read<AppState>().config;
    var preferida = _listaPrecoById(_vendedorTabelaId ?? config.tabelaVendaId);
    if (preferida != null) return preferida;

    if (config.tabelaVendaDescricao.isNotEmpty) {
      final alvo = config.tabelaVendaDescricao.toUpperCase();
      for (final r in _listasPreco) {
        if ((r['descricao'] ?? '').toString().toUpperCase() == alvo) {
          return r;
        }
      }
    }
    if (config.tabelaVendaCodigo.isNotEmpty) {
      final cod = config.tabelaVendaCodigo.trim();
      for (final r in _listasPreco) {
        if ((r['codigo'] ?? '').toString().trim() == cod) {
          return r;
        }
      }
    }

    // Fallback seguro: VAREJO / código 1 — nunca a 1ª alfabética (ATACADO).
    for (final r in _listasPreco) {
      final desc = (r['descricao'] ?? '').toString().toUpperCase();
      final cod = (r['codigo'] ?? '').toString().trim();
      if (desc.contains('VAREJO') || desc.contains('PADRAO') || desc.contains('PADRÃO') || cod == '1') {
        return r;
      }
    }
    return _listasPreco.isNotEmpty ? _listasPreco.first : null;
  }

  /// Sem cliente: tabela do vendedor. Com cliente + price_table_id: tabela do cliente.
  /// Alteração manual do dropdown é respeitada até trocar o cliente.
  void _aplicarListaPrecoPreferida({bool forcar = false}) {
    if (_listasPreco.isEmpty) return;

    final doCliente = _listaPrecoById(_asInt(_cliente?['price_table_id']));
    if (doCliente != null) {
      _listaPreco = doCliente;
      _listaPrecoManual = false;
      return;
    }

    if (!forcar && _listaPrecoManual && _listaPreco != null) return;

    _listaPreco = _listaPadraoVendedor();
    _listaPrecoManual = false;
  }

  Future<double> _precoDoProduto(Map<String, dynamic> produto, {double quantidade = 1}) {
    return ProductPreco.resolve(
      produto,
      listaPreco: _listaPreco,
      quantidade: quantidade,
      db: _db,
    );
  }

  Future<void> _carregarFormas() async {
    final rows = await _db.query('SELECT * FROM formas_pagamento ORDER BY codigo');
    if (!mounted) return;
    setState(() {
      _formas = rows;
      // Pré-seleciona a forma/prazo amarrados ao cliente; senão, a primeira forma.
      if (!_preselecionarDoCliente() && _formaId == null && rows.isNotEmpty) {
        _aplicarForma(rows.first['id'] as int?);
      }
    });
  }

  Map<String, dynamic>? _formaById(int? id) {
    for (final f in _formas) {
      if (f['id'] == id) return f;
    }
    return null;
  }

  Map<String, dynamic>? _tabelaById(int? id) {
    for (final t in _tabelas) {
      if (t['id'] == id) return t;
    }
    return null;
  }

  Map<String, dynamic>? _transportadoraById(int? id) {
    for (final t in _transportadoras) {
      if (_asInt(t['id']) == id) return t;
    }
    return null;
  }

  String _transportadoraItemLabel(Map<String, dynamic> t) {
    final codigo = (t['codigo'] ?? '').toString().trim();
    final nome = (t['nome'] ?? t['apelido'] ?? t['proprietario'] ?? '').toString().trim();
    if (codigo.isEmpty) return nome.isEmpty ? 'Transportadora' : nome;
    if (nome.isEmpty) return codigo;
    return '$codigo - $nome';
  }

  String? _transportadoraLabel(int? id) {
    final t = _transportadoraById(id);
    if (t == null) return null;
    return _transportadoraItemLabel(t);
  }

  List<Map<String, dynamic>> _parseTabelas(dynamic json) {
    try {
      final decoded = jsonDecode((json ?? '[]').toString());
      if (decoded is List) {
        return decoded.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      }
    } catch (_) {}
    return [];
  }

  /// Define a forma selecionada e recarrega as tabelas de prazo dela.
  ///
  /// [preservarPrazoNegociado]: ao reabrir pedido/orçamento, não substitui
  /// `condicao_pagamento` / `tabela_prazo_dias` pelo prazo da forma.
  void _aplicarForma(int? id, {bool preservarPrazoNegociado = false}) {
    final f = _formaById(id);
    _formaId = id;
    _forma = (f?['descricao'] ?? '').toString();
    _tabelas = _parseTabelas(f?['tabelas_json']);
    if (_tabelaById(_tabelaPrazoId) == null) {
      _tabelaPrazoId = null;
      if (!preservarPrazoNegociado) {
        _tabelaDias = null;
      }
    }
    if (preservarPrazoNegociado) return;

    // Quando o Prazo Avulso some (dinheiro/pix/prazo financeiro) ou fica
    // bloqueado (cliente com forma definida), limpa para não enviar prazo
    // inválido ao ERP.
    if (_avulsoOculto || _avulsoBloqueado) {
      _condicao.clear();
    }
    _aplicarPrazoFinanceiroDaForma();
  }

  /// Aplica (ou limpa) o prazo financeiro da forma atual no estado do pedido.
  void _aplicarPrazoFinanceiroDaForma() {
    final dias = diasPrazoFinanceiroDaForma(_formaById(_formaId));
    if (dias != null && dias.isNotEmpty) {
      _tabelaPrazoId = null;
      _tabelaDias = dias.join(',');
      _condicao.clear();
      return;
    }
    // Forma sem prazo financeiro válido: se não há tabela de prazo selecionada
    // nem engessada no cliente, limpa dias auto-aplicados e deixa Prazo Avulso.
    if (_tabelaPrazoId != null || _clienteComTabelaDefinida) return;
    final clientDias = (_cliente?['tabela_prazo_dias'] ?? '').toString().trim();
    if (clientDias.isNotEmpty) {
      _tabelaDias = clientDias;
      return;
    }
    _tabelaDias = null;
  }

  /// Aplica a forma/prazo pré-fixados no cadastro do cliente. Retorna true
  /// quando conseguiu pré-selecionar a forma.
  bool _preselecionarDoCliente() {
    final fid = _asInt(_cliente?['forma_pagamento_id']);
    final tid = _asInt(_cliente?['tabela_prazo_id']);
    var ok = false;
    if (fid != null && _formaById(fid) != null) {
      _aplicarForma(fid);
      ok = true;
    }
    if (tid != null) {
      // Garante a tabela do cadastro mesmo se a forma ainda não carregou as opções.
      if (_tabelaById(tid) != null || (_cliente?['tabela_prazo_dias'] ?? '').toString().trim().isNotEmpty) {
        _tabelaPrazoId = tid;
        _tabelaDias = (_cliente?['tabela_prazo_dias'] ?? _tabelaById(tid)?['dias'])?.toString();
        _condicao.clear();
        ok = true;
      }
    }
    return ok;
  }

  // ---- Cálculos ----------------------------------------------------------
  double get _subtotalItens => _itens.fold(0.0, (s, i) => s + i.total);
  double get _brutoItens => _itens.fold(0.0, (s, i) => s + i.bruto);
  double get _descontoItens => _itens.fold(0.0, (s, i) => s + i.desconto);
  double get _freteValor => _parseNum(_frete.text);
  double get _descontoPedido => _parseNum(_descValor.text);
  double get _total => (_subtotalItens - _descontoPedido + _freteValor).clamp(0.0, double.infinity).toDouble();

  double _parseNum(String s) => parseBrNumber(s);

  String _fmtInput(double v) => v.toStringAsFixed(2).replaceAll('.', ',');

  void _recalcDescontoDeValor() {
    if (_sincDesconto) return;
    _sincDesconto = true;
    final base = _subtotalItens;
    final pct = base > 0 ? (_descontoPedido / base * 100) : 0.0;
    _descPct.text = _fmtInput(pct);
    _sincDesconto = false;
    setState(() {});
  }

  void _recalcDescontoDePct() {
    if (_sincDesconto) return;
    _sincDesconto = true;
    final base = _subtotalItens;
    final pct = _parseNum(_descPct.text);
    _descValor.text = _fmtInput(base * pct / 100);
    _sincDesconto = false;
    setState(() {});
  }

  void _alterarDescPedidoPct(double delta) {
    final nova = (_parseNum(_descPct.text) + delta).clamp(0.0, 100.0).toDouble();
    _descPct.text = _fmtInput(nova);
    _recalcDescontoDePct();
  }

  void _alterarDescPedidoValor(double delta) {
    final nova = (_parseNum(_descValor.text) + delta).clamp(0.0, _subtotalItens).toDouble();
    _descValor.text = _fmtInput(nova);
    _recalcDescontoDeValor();
  }

  Widget _stepBtnPedido(IconData icon, VoidCallback? onTap) {
    final enabled = onTap != null;
    return Material(
      color: Brand.blue.withValues(alpha: enabled ? 0.1 : 0.05),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          width: 34,
          height: 42,
          child: Icon(icon, size: 18, color: enabled ? Brand.blue : const Color(0xFF94A3B8)),
        ),
      ),
    );
  }

  Widget _campoDescontoStepper({
    required TextEditingController controller,
    required String label,
    required VoidCallback onMinus,
    required VoidCallback onPlus,
    required ValueChanged<String> onChanged,
    String? suffix,
    bool enabled = true,
  }) {
    return Row(
      children: [
        _stepBtnPedido(Icons.remove_rounded, enabled ? onMinus : null),
        const SizedBox(width: 4),
        Expanded(
          child: TextField(
            controller: controller,
            enabled: enabled,
            readOnly: !enabled,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13 + Brand.textBump01cm, fontWeight: FontWeight.w700),
            decoration: InputDecoration(
              labelText: label,
              suffixText: suffix,
              isDense: true,
              filled: true,
              fillColor: enabled ? Colors.white : const Color(0xFFF8FAFC),
              contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
              ),
              disabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: Brand.blue, width: 1.4),
              ),
            ),
            onChanged: enabled ? onChanged : null,
          ),
        ),
        const SizedBox(width: 4),
        _stepBtnPedido(Icons.add_rounded, enabled ? onPlus : null),
      ],
    );
  }

  // ---- Ações -------------------------------------------------------------
  Future<void> _selecionarCliente() async {
    if (_somenteLeitura) return;
    final escolhido = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => const _BuscaSheet(tabela: 'customers', titulo: 'Selecionar cliente', campoNome: 'nome_razao'),
    );
    if (escolhido != null) {
      setState(() {
        _cliente = escolhido;
        _creditoLiberado = false;
        _preselecionarDoCliente();
        _aplicarListaPrecoPreferida(forcar: true);
      });
    }
  }

  Future<void> _adicionarItem() async {
    if (_somenteLeitura) return;
    if (_cliente == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Selecione o cliente antes de adicionar itens.')),
      );
      return;
    }
    final produto = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _BuscaSheet(
        tabela: 'products',
        titulo: 'Selecionar produto',
        campoNome: 'descricao',
        listaPreco: _listaPreco,
      ),
    );
    if (produto == null || !mounted) return;

    double preco;
    int? priceTableId;
    String? tabelaNivel;

    if (ProductPreco.usaTabPreco(produto)) {
      final opcoes = await ProductPreco.opcoesHabilitadas(produto, db: _db);
      if (!mounted) return;
      if (opcoes.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Produto com Tab. Preço sem tabelas habilitadas. Revise o cadastro e sincronize.',
            ),
          ),
        );
        return;
      }
      final escolha = await showTabPrecoSheet(
        context,
        produtoNome: (produto['descricao'] ?? '').toString(),
        opcoes: opcoes,
        preferidoPriceTableId: _asInt(_listaPreco?['id']),
      );
      if (escolha == null || !mounted) return;
      preco = escolha.preco;
      priceTableId = escolha.priceTableId;
      tabelaNivel = escolha.nivel;
    } else {
      preco = await _precoDoProduto(produto);
      if (!mounted) return;
    }

    final item = await showModalBottomSheet<_ItemPedido>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _ItemFormSheet(
        descricao: (produto['descricao'] ?? '').toString(),
        precoUnitario: preco,
        productId: produto['id'] as int,
        produto: produto,
        listaPreco: _listaPreco,
        tabelaNivel: tabelaNivel,
        priceTableId: priceTableId,
        descontoReaisModo: context.read<AppState>().config.descontoReaisItemModo,
        permitirAlterarPreco: context.read<AppState>().config.alterarPrecoUnitario,
      ),
    );
    if (item == null) return;

    setState(() {
      _itens.insert(0, item);
      _recalcDescontoDePct();
    });
  }

  Future<void> _editarItem(int indice) async {
    if (_somenteLeitura) return;
    final item = _itens[indice];
    final atualizado = await showModalBottomSheet<_ItemPedido>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _ItemFormSheet(
        productId: item.productId,
        descricao: item.descricao,
        precoUnitario: item.precoUnitario,
        precoOriginal: item.precoOriginal,
        quantidadeInicial: item.quantidade,
        descontoPctInicial: item.descontoPercentualExibicao,
        descontoValorInicial: item.descontoValorExibicao,
        descontoEmReais: item.descontoEmReais,
        descontoLinhaFixa: item.descontoLinhaFixa,
        descontoReaisModo: context.read<AppState>().config.descontoReaisItemModo,
        tabelaNivel: item.tabelaNivel,
        priceTableId: item.priceTableId,
        permitirAlterarPreco: context.read<AppState>().config.alterarPrecoUnitario,
        confirmLabel: 'Salvar alterações',
      ),
    );
    if (atualizado == null || !mounted) return;

    setState(() {
      _itens[indice] = atualizado;
      _recalcDescontoDePct();
    });
  }

  /// Pedido exige GPS; orçamento coleta só se já estiver liberado.
  Future<(double?, double?)?> _resolverGps() async {
    if (_tipo == 'pedido') {
      final pos = await GpsObrigatorio.obter(
        context,
        finalidade: 'finalizar o pedido',
      );
      if (pos == null) return null;
      return (pos.latitude, pos.longitude);
    }
    return GpsObrigatorio.coletarOpcional();
  }

  String _formaTipo() => (_formaById(_formaId)?['tipo'] ?? '').toString();

  bool _isFormaPix() => _formaTipo() == 'pix';

  /// Cliente já tem forma de pagamento amarrada no cadastro.
  bool get _clienteComFormaDefinida => _asInt(_cliente?['forma_pagamento_id']) != null;

  /// Cliente já tem tabela de prazo amarrada no cadastro (engessado).
  bool get _clienteComTabelaDefinida => _asInt(_cliente?['tabela_prazo_id']) != null;

  String? get _modoPrazoForma => lerParcelasForma(_formaById(_formaId)).$3;

  String _textoPrazoParcelamentoFixo() {
    if (_clienteComTabelaDefinida) {
      final dias = _diasDe((_tabelaDias ?? _cliente?['tabela_prazo_dias'] ?? '').toString());
      if (dias.isEmpty) return '—';
      return '${dias.join(', ')} dias';
    }
    final dias = diasPrazoFinanceiroDaForma(_formaById(_formaId)) ?? const <int>[];
    if (dias.isEmpty) return '—';
    return '${dias.join(', ')} dias';
  }

  Widget _prazoParcelamentoInfo(String texto) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Text(
        texto,
        style: TextStyle(
          fontSize: 14 + Brand.textBump01cm,
          fontWeight: FontWeight.w600,
          color: const Color(0xFF334155),
        ),
      ),
    );
  }

  /// Forma com prazo financeiro válido (mesmo critério do ERP).
  bool get _formaTemPrazoFinanceiroValido {
    final (max, intervalo, modo) = lerParcelasForma(_formaById(_formaId));
    return isPrazoFinanceiroValido(max, intervalo, modo);
  }

  /// Regra 2: Prazo Avulso some em formas à vista (dinheiro/pix) ou quando a
  /// forma já traz prazo financeiro configurado (ex.: BOLETO 7).
  bool get _avulsoOculto =>
      _formaTipo() == 'dinheiro' ||
      _formaTipo() == 'pix' ||
      _formaTemPrazoFinanceiroValido;

  /// Regra 1: Prazo Avulso bloqueado quando o cliente já tem forma/tabela
  /// no cadastro ou quando o Prazo/Parcelamento está selecionado.
  bool get _avulsoBloqueado =>
      _clienteComFormaDefinida || _clienteComTabelaDefinida || _tabelaPrazoId != null;

  /// Regra 3: havendo Prazo Avulso preenchido, o Prazo/Parcelamento some.
  bool get _avulsoPreenchido => _condicao.text.trim().isNotEmpty;

  /// Boletos vencidos e/ou limite de crédito — pedido vai para liberação no ERP.
  Future<bool> _confirmarCreditoCliente() async {
    if (_tipo != 'pedido') return true;

    final clienteId = (_cliente?['id'] as num?)?.toInt();
    if (clienteId == null) return true;

    final alerta = await ClienteCreditoCheck.verificar(
      clienteId: clienteId,
      totalPedido: _total,
    );
    if (alerta == null) {
      _creditoLiberado = false;
      _creditoAlerta = null;
      return true;
    }

    if (!mounted) return false;

    final liberar = await CreditoAlertDialog.show(context, alerta: alerta);

    if (liberar) {
      _creditoLiberado = true;
      _creditoAlerta = alerta;
    }
    return liberar;
  }

  Future<void> _salvar() async {
    if (_somenteLeitura) return;
    if (_salvando) return;
    if (_cliente == null || _itens.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Selecione um cliente e ao menos um item.')),
      );
      return;
    }

    setState(() => _salvando = true);

    final gps = await _resolverGps();
    if (gps == null) {
      if (mounted) setState(() => _salvando = false);
      return;
    }
    if (!mounted) return;
    final (lat, lng) = gps;

    if (!await _confirmarCreditoCliente()) {
      if (mounted) setState(() => _salvando = false);
      return;
    }

    // Reabertura de pedido já pago no Pix: nunca gera nova cobrança (pagamento duplicado).
    // Mantém o Pix pago e exige o mesmo valor e a mesma forma de pagamento.
    if (_tipo == 'pedido' && _temPixPago) {
      final pago = _pixValorPago!;
      if (!_isFormaPix() || (_total - pago).abs() > 0.05) {
        if (mounted) setState(() => _salvando = false);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Pedido já pago via Pix (${brMoney(pago)}). Mantenha a forma Pix e o total '
              'igual ao valor pago, ou cancele a edição.',
            ),
          ),
        );
        return;
      }
      await _persistirPedido(
        uuid: _pedidoUuid,
        lat: lat,
        lng: lng,
        pixExtra: {
          'pix_pago': true,
          'pix_cobranca_id': _pixCobrancaIdPago,
          'pix_valor': pago,
        },
      );
      return;
    }

    // Pedido pago no Pix: tenta QR só se a API PIX estiver habilitada no ERP.
    if (_tipo == 'pedido' && _isFormaPix()) {
      final state = context.read<AppState>();
      if (!state.config.pixApiHabilitada) {
        await _persistirPedido(uuid: _pedidoUuid, lat: lat, lng: lng);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('API PIX desabilitada no ERP. Pedido salvo normalmente.'),
            ),
          );
        }
        return;
      }
      final syncStatus = state.sync.status;
      if (syncStatus == SyncStatus.offline) {
        if (!mounted) return;
        setState(() => _salvando = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Pix precisa de internet. Troque a forma de pagamento ou aguarde a conexão.'),
          ),
        );
        return;
      }
      await _fluxoPix(lat: lat, lng: lng);
      return;
    }

    await _persistirPedido(uuid: _pedidoUuid, lat: lat, lng: lng);
  }

  /// Gera a cobrança Pix, abre o QR e — se pago — persiste/envia o pedido.
  /// Se a API falhar, grava o pedido normalmente (sem travar o vendedor).
  Future<void> _fluxoPix({double? lat, double? lng}) async {
    final uuid = _pedidoUuid;

    Map<String, dynamic> cobranca;
    try {
      cobranca = await context.read<AppState>().api.criarPix(
            origem: 'pedido',
            ref: uuid,
            valor: _total,
            payerEmail: (_cliente?['email'] ?? '').toString(),
          );
    } catch (e) {
      if (!mounted) return;
      // Qualquer erro de PIX (desabilitado, token, rede…): grava o pedido.
      final msg = e is ApiException ? e.message : e.toString();
      final code = e is ApiException ? e.code : null;
      if (code == 'pix_ja_pago') {
        // O ERP já recebeu o Pix deste pedido: não cobra de novo nem grava sem o Pix.
        setState(() => _salvando = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$msg Cancele a edição e reabra o pedido para atualizar os dados.')),
        );
        return;
      }
      if (code == 'pix_desabilitado' ||
          msg.toLowerCase().contains('desabilitad')) {
        final cfg = context.read<AppState>().config;
        if (cfg.pixApiHabilitada) {
          cfg.pixApiHabilitada = false;
          await cfg.save();
        }
      }
      await _persistirPedido(uuid: uuid, lat: lat, lng: lng);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Pix indisponível. Pedido salvo normalmente.'),
        ),
      );
      return;
    }

    if (!mounted) return;
    final pago = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => PixQrScreen(cobranca: cobranca)),
    );

    if (!mounted) return;
    if (pago == true) {
      await _persistirPedido(
        uuid: uuid,
        lat: lat,
        lng: lng,
        pixExtra: {'pix_pago': true, 'pix_cobranca_id': cobranca['id']},
      );
    } else {
      setState(() => _salvando = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text(
                'Pix não confirmado. Tente novamente ou troque a forma de pagamento.')),
      );
    }
  }

  Future<void> _persistirPedido({
    required String uuid,
    double? lat,
    double? lng,
    Map<String, dynamic>? pixExtra,
  }) async {
    if (mounted) setState(() => _salvando = true);

    final itensJson = jsonEncode(_itens.map((i) => i.toJson()).toList());

    // Garante que o prazo financeiro da forma vá no payload quando não há
    // prazo avulso/tabela negociados (offline, consistente com o ERP).
    var tabelaDiasPayload = (_tabelaDias ?? '').trim();
    final condicaoPayload = _condicao.text.trim();
    if (tabelaDiasPayload.isEmpty && condicaoPayload.isEmpty) {
      final diasAuto = diasPrazoFinanceiroDaForma(_formaById(_formaId));
      if (diasAuto != null && diasAuto.isNotEmpty) {
        tabelaDiasPayload = diasAuto.join(',');
        _tabelaDias = tabelaDiasPayload;
      }
    }

    final extra = <String, dynamic>{
      'percentual_desconto': _parseNum(_descPct.text),
      'forma_pagamento': _forma,
      'forma_pagamento_id': _formaId,
      'caixa_id': context.read<AppState>().config.caixaId,
      'caixa_nome': context.read<AppState>().config.caixaNome,
      'tabela_prazo_id': _tabelaPrazoId,
      'tabela_prazo_dias': tabelaDiasPayload.isEmpty ? _tabelaDias : tabelaDiasPayload,
      'condicao_pagamento': condicaoPayload,
      'price_table_id': _listaPreco?['id'],
      'lista_preco_nome': _listaPreco?['descricao'],
      'frete': _freteValor,
      'transportadora_id': _transportadoraId,
      'transportadora_nome': _transportadoraLabel(_transportadoraId),
      if (_creditoAlerta != null) ..._creditoAlerta!.toPayload(),
      if (_creditoLiberado) 'credito_liberado': true,
      if (_orcamentoOrigemUuid != null) 'orcamento_origem_uuid': _orcamentoOrigemUuid,
      if (_orcamentoOrigemNumero != null) 'orcamento_origem_numero': _orcamentoOrigemNumero,
      if (_reabrindo) 'reabertura': true,
      if (pixExtra != null) ...pixExtra,
    };

    await _db.insertOutbox({
      'uuid': uuid,
      'cliente_id': _cliente!['id'],
      'tipo': _tipo,
      'observacoes': _obs.text,
      'desconto_valor': _descontoPedido,
      'total': _total,
      'latitude': lat,
      'longitude': lng,
      'itens_json': itensJson,
      'created_at': (_reabrindo ? _criadoEmOriginal : null) ??
          DateTime.now().toUtc().toIso8601String(),
      'status': _creditoAlerta != null ? 'financeiro' : 'pendente',
      'erro': null,
      // Reabertura: mantém DAV/número local até o push confirmar os mesmos valores.
      'numero': _reabrindo ? _numeroPreservado : null,
      'numero_pedido': _reabrindo ? _numeroPedidoPreservado : null,
      'extra_json': jsonEncode(extra),
    });

    if (!mounted) return;
    context.read<AppState>().sync.syncNow();

    setState(() => _salvando = false);

    final tipoLabel = _tipo == 'orcamento' ? 'orçamento' : 'pedido';
    final clienteNome = (_cliente?['nome_razao'] ?? 'Cliente').toString();
    final whats = _telefoneWhatsAppCliente(_cliente);
    final email = (_cliente?['email'] ?? '').toString().trim();
    final msgPadrao = _tipo == 'orcamento'
        ? 'Segue orçamento ($clienteNome).'
        : 'Segue pedido ($clienteNome).';

    final envio = await showPedidoEnvioDialog(
      context,
      tipoLabel: tipoLabel,
      clienteNome: clienteNome,
      whatsappInicial: whats,
      emailInicial: email,
      mensagemInicial: msgPadrao,
    );

    if (!mounted) return;

    if (envio != null) {
      if (envio.canal == PedidoEnvioCanal.whatsapp) {
        await PedidoDocumentActions.enviarWhatsApp(
          context,
          uuid,
          telefone: envio.whatsapp,
          mensagem: envio.mensagem,
        );
      } else {
        await PedidoDocumentActions.enviarEmail(
          context,
          uuid,
          email: envio.email,
          mensagem: envio.mensagem,
        );
      }
    }

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          envio == null
              ? 'Pedido salvo. Será sincronizado automaticamente.'
              : 'Pedido salvo e enviado. Será sincronizado automaticamente.',
        ),
      ),
    );

    // Após salvar (e eventual envio), volta à tela inicial do app.
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  String _telefoneWhatsAppCliente(Map<String, dynamic>? c) {
    if (c == null) return '';
    for (final key in ['whatsapp', 'celular1', 'fone1']) {
      final raw = (c[key] ?? '').toString().trim();
      if (raw.isNotEmpty) return raw;
    }
    return '';
  }

  @override
  Widget build(BuildContext context) {
    final titulo = _somenteLeitura
        ? (_tipo == 'orcamento' ? 'Visualizar Orçamento' : 'Visualizar Pedido')
        : (_orcamentoOrigemUuid != null && _tipo == 'pedido'
            ? 'Pedido (do orçamento${_orcamentoOrigemNumero != null ? ' $_orcamentoOrigemNumero' : ''})'
            : (_tipo == 'orcamento' ? 'Cadastro de Orçamento' : 'Cadastro de Pedido'));
    return Scaffold(
      backgroundColor: Brand.bg,
      appBar: AppBar(
        titleSpacing: 8,
        title: Text(
          titulo,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 16 + Brand.textBump01cm, fontWeight: FontWeight.w600, letterSpacing: 0.2),
        ),
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: Brand.blue,
        foregroundColor: Colors.white,
        toolbarHeight: 44,
        leadingWidth: 56,
        leading: Padding(
          padding: const EdgeInsets.only(left: 8),
          child: Center(
            child: Material(
              color: Colors.white.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(10),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => Navigator.maybePop(context),
                child: const SizedBox(
                  width: 40,
                  height: 40,
                  child: Icon(Icons.arrow_back_rounded, color: Colors.white, size: 22),
                ),
              ),
            ),
          ),
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(36),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 2),
            child: TabBar(
              controller: _tabController,
              indicatorSize: TabBarIndicatorSize.tab,
              dividerColor: Colors.transparent,
              indicatorWeight: 2.5,
              indicatorColor: Colors.white,
              labelColor: Colors.white,
              unselectedLabelColor: Colors.white60,
              labelPadding: EdgeInsets.zero,
              labelStyle: TextStyle(fontSize: 12.5 + Brand.textBump01cm, fontWeight: FontWeight.w700, letterSpacing: 0.3),
              unselectedLabelStyle: TextStyle(fontSize: 12.5 + Brand.textBump01cm, fontWeight: FontWeight.w500),
              tabs: [
                Tab(height: 32, child: _tabLabel(1, 'Dados')),
                Tab(height: 32, child: _tabLabel(2, 'Itens')),
                Tab(height: 32, child: _tabLabel(3, 'Resumo')),
              ],
            ),
          ),
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _abaDados(),
          _abaItens(),
          _abaResumo(),
        ],
      ),
      // Barra com Total + Salvar/Cancelar aparece apenas na aba Resumo.
      bottomNavigationBar: _tabController.index == 2 ? _barraAcoes() : null,
    );
  }

  Widget _tabLabel(int n, String label) {
    final i = n - 1;
    final active = _tabController.index == i;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 16,
          height: 16,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? Colors.white : Colors.white24,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            '$n',
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w800,
              height: 1,
              color: active ? Brand.blue : Colors.white70,
            ),
          ),
        ),
        const SizedBox(width: 5),
        Text(label),
      ],
    );
  }

  // ---- Aba 1: Dados ------------------------------------------------------
  Widget _abaDados() {
    final limite = (_cliente?['limite_credito'] as num?)?.toDouble();
    final empresa = context.read<AppState>().config.empresaNome;

    return ListView(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 12),
      children: [
        _filialCard(empresa.isEmpty ? 'Empresa padrão' : empresa),
        _section(
          icon: Icons.person_outline,
          titulo: 'Cliente',
          trailing: _obsCliente.isEmpty
              ? null
              : _botaoObsClienteHeader(),
          filhos: [
            _clienteCard(limite: limite),
          ],
        ),
        _section(icon: Icons.description_outlined, titulo: 'Dados do Pedido', filhos: [
          _pedidoNumeroCard(),
          _field('Tipo de Pedido *', _dropdown<String>(
            value: _tipo,
            items: const {'pedido': '1 - Pedido', 'orcamento': '2 - Orçamento'},
            enabled: !_somenteLeitura,
            onChanged: (v) => setState(() => _tipo = v ?? 'pedido'),
          )),
          _field('Lista de Preço', _dropdown<int?>(
            value: _listaPreco?['id'] as int?,
            items: {
              for (final l in _listasPreco)
                (l['id'] as int): '${l['codigo'] ?? ''} - ${l['descricao'] ?? ''}'.trim()
            },
            hint: 'Tabela do vendedor',
            enabled: !_somenteLeitura,
            onChanged: (id) => setState(() {
              _listaPreco = _listaPrecoById(id);
              _listaPrecoManual = true;
            }),
          )),
          _infoTile(icon: Icons.event_outlined, label: 'Data de Emissão', value: _dataHoraAgora()),
        ]),
        _section(icon: Icons.local_shipping_outlined, titulo: 'Entrega', filhos: [
          _enderecoCard(),
        ]),
        _section(icon: Icons.payments_outlined, titulo: 'Pagamento', filhos: [
          _field('Forma de Pagamento *', _dropdown<int?>(
            value: _formaId,
            items: {
              for (final f in _formas)
                (f['id'] as int): '${f['codigo'] ?? ''} - ${f['descricao'] ?? ''}'.trim()
            },
            hint: _formas.isEmpty
                ? 'Sincronize para carregar'
                : (_clienteComFormaDefinida ? 'Definido no cadastro do cliente' : 'Selecione'),
            enabled: !_somenteLeitura && !_clienteComFormaDefinida,
            onChanged: (id) => setState(() => _aplicarForma(id)),
          )),
          if (!_avulsoOculto)
            _field('Prazo Avulso',
                _campoTexto(_condicao,
                    hint: _clienteComFormaDefinida || _clienteComTabelaDefinida
                        ? 'Definido no cadastro do cliente'
                        : (_tabelaPrazoId != null
                            ? 'Use o prazo/parcelamento'
                            : 'Ex.: 30,60,90'),
                    enabled: !_somenteLeitura && !_avulsoBloqueado,
                    onChanged: (v) => setState(() {
                          if (v.trim().isNotEmpty) {
                            _tabelaPrazoId = null;
                            _tabelaDias = null;
                          }
                        }))),
          if (!_avulsoPreenchido && (_clienteComTabelaDefinida || _modoPrazoForma == 'financeiro'))
            _field('Prazo / Parcelamento', _prazoParcelamentoInfo(_textoPrazoParcelamentoFixo()))
          else if (!_avulsoPreenchido &&
              _tabelas.isNotEmpty &&
              podeEscolherTabelaPrazo(
                modoPrazo: _modoPrazoForma,
                clienteTemTabelaFixa: _clienteComTabelaDefinida,
              ))
            _field('Prazo / Parcelamento', _dropdown<int?>(
              value: _tabelaPrazoId,
              items: {
                for (final t in _tabelas) (t['id'] as int): '${t['dias'] ?? ''} dias'.trim(),
                // Garante a tabela engessada do cliente mesmo se não vier na forma.
                if (_clienteComTabelaDefinida &&
                    _tabelaPrazoId != null &&
                    !_tabelas.any((t) => (t['id'] as int?) == _tabelaPrazoId))
                  _tabelaPrazoId!: '${_tabelaDias ?? '—'} dias'.trim(),
              },
              hint: _clienteComTabelaDefinida
                  ? 'Definido no cadastro do cliente'
                  : 'À vista',
              enabled: !_somenteLeitura && !_clienteComTabelaDefinida,
              onChanged: (id) => setState(() {
                _tabelaPrazoId = id;
                _tabelaDias = _tabelaById(id)?['dias']?.toString();
                if (id != null) {
                  _condicao.clear();
                }
              }),
            )),
          _vencimentosPreview(),
        ]),
        _section(icon: Icons.local_shipping_outlined, titulo: 'Transportadora', filhos: [
          _field(
            'Transportadora',
            _dropdown<int?>(
              value: _transportadoraId,
              items: {
                for (final t in _transportadoras)
                  if (_asInt(t['id']) case final int id)
                    id: _transportadoraItemLabel(t),
              },
              hint: _transportadoras.isEmpty ? 'Sincronize para carregar' : 'Selecione',
              enabled: !_somenteLeitura,
              onChanged: (id) => setState(() => _transportadoraId = id),
            ),
          ),
          _field('Valor do Frete', _campoTexto(_frete,
              teclado: const TextInputType.numberWithOptions(decimal: true),
              prefix: 'R\$ ',
              enabled: !_somenteLeitura,
              onChanged: (_) => setState(() {}))),
        ]),
      ],
    );
  }

  // ---- Aba 2: Itens ------------------------------------------------------
  Widget _abaItens() {
    return Column(
      children: [
        Container(
          margin: const EdgeInsets.fromLTRB(10, 8, 10, 0),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Colors.white, Color.lerp(Colors.white, Brand.blue, 0.04)!],
            ),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Brand.blue.withValues(alpha: 0.1)),
            boxShadow: [
              BoxShadow(color: Brand.blue.withValues(alpha: 0.07), blurRadius: 8, offset: const Offset(0, 3)),
            ],
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(child: _resumoCompacto('Itens', '${_itens.length}')),
                  Expanded(child: _resumoCompacto('Bruto', brMoney(_brutoItens))),
                  Expanded(child: _resumoCompacto('Produtos', brMoney(_subtotalItens))),
                ],
              ),
              if (_descontoItens > 0 || _descontoPedido > 0 || _freteValor > 0) ...[
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    if (_descontoItens > 0)
                      _chipResumo('Desc. itens', brMoney(_descontoItens), Colors.orange.shade800),
                    if (_descontoPedido > 0)
                      _chipResumo('Desc. pedido', brMoney(_descontoPedido), Colors.orange.shade800),
                    if (_freteValor > 0) _chipResumo('Frete', brMoney(_freteValor), const Color(0xFF475569)),
                  ],
                ),
              ],
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 6),
                child: Divider(height: 1),
              ),
              _resumoRow('Valor total', brMoney(_total), destaque: true, compacto: true),
            ],
          ),
        ),
        if (!_somenteLeitura)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
            child: FilledButton.icon(
              onPressed: _adicionarItem,
              icon: const Icon(Icons.add_rounded, size: 20),
              label: Text('Adicionar item',
                  style: TextStyle(fontSize: 14 + Brand.textBump01cm, fontWeight: FontWeight.w700)),
              style: FilledButton.styleFrom(
                backgroundColor: Brand.blue,
                minimumSize: const Size.fromHeight(42),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ),
        Expanded(
          child: _itens.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.inventory_2_outlined, size: 40, color: Colors.grey.shade400),
                      const SizedBox(height: 6),
                      Text('Nenhum item.', style: TextStyle(color: Colors.black.withValues(alpha: 0.45), fontSize: 13 + Brand.textBump01cm)),
                    ],
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                  itemCount: _itens.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 3),
                  itemBuilder: (_, i) => _ItemListaTile(
                    key: ValueKey('item-$i-${_itens[i].productId}-${_itens[i].quantidade}'),
                    indice: i + 1,
                    item: _itens[i],
                    somenteLeitura: _somenteLeitura,
                    onTap: _somenteLeitura ? null : () => _editarItem(i),
                    onRemove: _somenteLeitura
                        ? null
                        : () {
                            setState(() => _itens.removeAt(i));
                            _recalcDescontoDePct();
                          },
                  ),
                ),
        ),
      ],
    );
  }

  Widget _resumoCompacto(String label, String valor) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 11 + Brand.textBump01cm, color: Colors.black.withValues(alpha: 0.45))),
        const SizedBox(height: 2),
        Text(valor, style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13 + Brand.textBump01cm, color: Color(0xFF263238))),
      ],
    );
  }

  Widget _chipResumo(String label, String valor, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text('$label: $valor', style: TextStyle(fontSize: 11 + Brand.textBump01cm, fontWeight: FontWeight.w600, color: color)),
    );
  }

  // ---- Aba 3: Resumo -----------------------------------------------------
  Widget _abaResumo() {
    final pctItens = _brutoItens > 0 ? (_descontoItens / _brutoItens * 100) : 0.0;
    final descTotal = _descontoItens + _descontoPedido;
    final pctTotal = _brutoItens > 0 ? (descTotal / _brutoItens * 100) : 0.0;
    final diasPrazo = _diasEfetivos();
    final aVista = diasPrazo.isEmpty;
    final formaLabel = _forma.trim().isEmpty ? '—' : _forma.trim();

    return ListView(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 12),
      children: [
        _section(icon: Icons.inventory_2_outlined, titulo: 'Dados dos itens', filhos: [
          _resumoRow('Preço de tabela', brMoney(_brutoItens), compacto: true),
          _resumoRow('Desconto nos itens', '${brMoney(_descontoItens)} (${pctItens.toStringAsFixed(2)}%)', compacto: true),
          _resumoRow('Produtos c/ desconto', brMoney(_subtotalItens), compacto: true),
        ]),
        _section(icon: Icons.percent_outlined, titulo: 'Desconto do pedido', filhos: [
          Row(
            children: [
              Expanded(
                child: _campoDescontoStepper(
                  controller: _descPct,
                  label: 'Desc. %',
                  suffix: '%',
                  enabled: !_somenteLeitura,
                  onMinus: () => _alterarDescPedidoPct(-1),
                  onPlus: () => _alterarDescPedidoPct(1),
                  onChanged: (_) => _recalcDescontoDePct(),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _campoDescontoStepper(
                  controller: _descValor,
                  label: 'Desc. R\$',
                  enabled: !_somenteLeitura,
                  onMinus: () => _alterarDescPedidoValor(-1),
                  onPlus: () => _alterarDescPedidoValor(1),
                  onChanged: (_) => _recalcDescontoDeValor(),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          _resumoRow('Descontos totais', '${brMoney(descTotal)} (${pctTotal.toStringAsFixed(2)}%)', compacto: true),
        ]),
        _section(icon: Icons.receipt_long_outlined, titulo: 'Totais do pedido', filhos: [
          _resumoRow('Valor dos produtos', brMoney(_subtotalItens), compacto: true),
          _resumoRow('Frete', brMoney(_freteValor), compacto: true),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 4),
            child: Divider(height: 1, color: Color(0xFFE2E8F0)),
          ),
          _resumoRow('Valor total', brMoney(_total), destaque: true, compacto: true),
          _resumoRow('Forma de pagamento', formaLabel, compacto: true),
        ]),
        if (!aVista)
          _section(icon: Icons.calendar_month_outlined, titulo: 'Parcelas', filhos: [
            _parcelasResumo(diasPrazo),
          ]),
        _section(icon: Icons.notes_outlined, titulo: 'Observações', filhos: [
          _botaoObservacao(
            icone: Icons.edit_note_outlined,
            titulo: 'Obs. do pedido',
            preenchido: _obs.text.trim().isNotEmpty,
            onTap: _abrirObsPedido,
          ),
          const SizedBox(height: 4),
        ]),
      ],
    );
  }

  String get _obsCliente => (_cliente?['observacoes'] ?? '').toString().trim();

  Widget _botaoObsClienteHeader() {
    return Material(
      color: Brand.blue.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(6),
      child: InkWell(
        onTap: _abrirObsCliente,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.notes_outlined, size: 14, color: Brand.blue),
              const SizedBox(width: 4),
              Text(
                'Obs.',
                style: TextStyle(
                  fontSize: 11 + Brand.textBump01cm,
                  fontWeight: FontWeight.w700,
                  color: Brand.blue,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _botaoObservacao({
    required IconData icone,
    required String titulo,
    required bool preenchido,
    required VoidCallback onTap,
  }) {
    return Material(
      color: preenchido ? Brand.blue.withValues(alpha: 0.08) : const Color(0xFFF8FAFC),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: preenchido ? Brand.blue.withValues(alpha: 0.35) : const Color(0xFFE2E8F0),
            ),
          ),
          child: Row(
            children: [
              Icon(icone, size: 20, color: Brand.blue),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  titulo,
                  style: TextStyle(
                    fontSize: 12 + Brand.textBump01cm,
                    fontWeight: FontWeight.w700,
                    color: const Color(0xFF334155),
                  ),
                ),
              ),
              if (preenchido)
                Container(
                  width: 8,
                  height: 8,
                  decoration: const BoxDecoration(
                    color: Brand.green,
                    shape: BoxShape.circle,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _abrirObsPedido() async {
    final original = _obs.text;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          'Observações do pedido',
          style: TextStyle(fontSize: 16 + Brand.textBump01cm, fontWeight: FontWeight.w700),
        ),
        content: TextField(
          controller: _obs,
          autofocus: !_somenteLeitura,
          readOnly: _somenteLeitura,
          maxLines: 6,
          minLines: 4,
          textCapitalization: TextCapitalization.sentences,
          style: TextStyle(fontSize: 14 + Brand.textBump01cm),
          decoration: InputDecoration(
            hintText: _somenteLeitura ? 'Sem observações' : 'Digite as observações do pedido…',
            filled: true,
            fillColor: const Color(0xFFF8FAFC),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Brand.blue, width: 1.4),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              _obs.text = original;
              Navigator.pop(ctx, false);
            },
            child: Text(_somenteLeitura ? 'Fechar' : 'Cancelar'),
          ),
          if (!_somenteLeitura)
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Brand.blue),
              onPressed: () {
                _obs.text = _obs.text.trim();
                Navigator.pop(ctx, true);
              },
              child: const Text('Salvar'),
            ),
        ],
      ),
    );
    if (!mounted) return;
    if (ok != true) {
      _obs.text = original;
    }
    setState(() {});
  }

  Future<void> _abrirObsCliente() async {
    final texto = _obsCliente;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          'Observações do cliente',
          style: TextStyle(fontSize: 16 + Brand.textBump01cm, fontWeight: FontWeight.w700),
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 280),
          child: SingleChildScrollView(
            child: Text(
              texto.isEmpty ? 'Este cliente não possui observações cadastradas.' : texto,
              style: TextStyle(
                fontSize: 14 + Brand.textBump01cm,
                height: 1.35,
                color: texto.isEmpty ? const Color(0xFF94A3B8) : const Color(0xFF334155),
                fontStyle: texto.isEmpty ? FontStyle.italic : FontStyle.normal,
              ),
            ),
          ),
        ),
        actions: [
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Brand.blue),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Fechar'),
          ),
        ],
      ),
    );
  }

  /// Prévia detalhada das parcelas: nº, vencimento, forma de pagamento e valor.
  /// Quando não há prazo (à vista), mostra uma única parcela com vencimento hoje.
  /// Converte uma string "30,60,90" em lista de dias [30, 60, 90].
  List<int> _diasDe(String s) => s
      .split(',')
      .map((d) => int.tryParse(d.trim()))
      .whereType<int>()
      .toList();

  /// Dias de prazo efetivos para gerar os vencimentos.
  /// Prioridade (alinhada ao ERP): Prazo Avulso → tabela_prazo_dias →
  /// prazo financeiro da forma → vazio (à vista / mesmo dia no resumo).
  List<int> _diasEfetivos() {
    final avulso = _diasDe(_condicao.text);
    if (avulso.isNotEmpty) return avulso;
    final tabela = _diasDe(_tabelaDias ?? '');
    if (tabela.isNotEmpty) return tabela;
    return diasPrazoFinanceiroDaForma(_formaById(_formaId)) ?? const <int>[];
  }

  Widget _parcelasResumo(List<int> dias) {
    if (dias.isEmpty) return const SizedBox.shrink();

    final n = dias.length;
    final total = _total;
    final hoje = DateTime.now();

    // Divide o total em centavos para evitar diferença de arredondamento;
    // a última parcela recebe o eventual resto.
    final parcelaBase = (total / n * 100).floorToDouble() / 100;

    final linhas = <Widget>[];
    for (var i = 0; i < n; i++) {
      final valor = i == n - 1
          ? double.parse((total - parcelaBase * (n - 1)).toStringAsFixed(2))
          : parcelaBase;
      final venc = hoje.add(Duration(days: dias[i]));
      linhas.add(Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '${i + 1}ª — ${_fmtData(venc)}',
                style: TextStyle(
                  fontSize: 12 + Brand.textBump01cm,
                  fontWeight: FontWeight.w600,
                  color: const Color(0xFF334155),
                  height: 1.2,
                ),
              ),
            ),
            Text(
              brMoney(valor),
              style: TextStyle(
                fontSize: 13 + Brand.textBump01cm,
                fontWeight: FontWeight.w700,
                color: Brand.green,
              ),
            ),
          ],
        ),
      ));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text(
            '$n parcela${n > 1 ? 's' : ''}',
            style: TextStyle(
              fontSize: 10 + Brand.textBump01cm,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
              color: const Color(0xFF64748B),
            ),
          ),
        ),
        ...linhas,
      ],
    );
  }

  // ---- Barra de ações ----------------------------------------------------
  Widget _barraAcoes() {
    ButtonStyle btnStyle(Color bg) => FilledButton.styleFrom(
          backgroundColor: bg,
          foregroundColor: Colors.white,
          disabledBackgroundColor: bg.withValues(alpha: 0.45),
          disabledForegroundColor: Colors.white70,
          minimumSize: const Size(0, 48),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          textStyle: TextStyle(fontSize: 14 + Brand.textBump01cm, fontWeight: FontWeight.w700),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          visualDensity: VisualDensity.standard,
        );

    return SafeArea(
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        decoration: const BoxDecoration(
          color: Colors.white,
          boxShadow: [BoxShadow(color: Colors.black12, blurRadius: 6, offset: Offset(0, -2))],
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Valor total',
                    style: TextStyle(
                      fontSize: 12 + Brand.textBump01cm,
                      fontWeight: FontWeight.w600,
                      color: Colors.black54,
                    ),
                  ),
                  Text(
                    brMoney(_total),
                    style: TextStyle(
                      fontSize: 22 + Brand.textBump01cm,
                      fontWeight: FontWeight.w800,
                      height: 1.15,
                      color: Brand.green,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            if (_somenteLeitura)
              FilledButton.icon(
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close, size: 20),
                label: const Text('Fechar'),
                style: btnStyle(Brand.blue),
              )
            else ...[
              FilledButton.icon(
                onPressed: _salvando ? null : () => Navigator.pop(context),
                icon: const Icon(Icons.close, size: 20),
                label: const Text('Cancelar'),
                style: btnStyle(const Color(0xFFDC2626)),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _salvando ? null : _salvar,
                icon: _salvando
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : Icon(
                        _tipo == 'pedido' &&
                                _isFormaPix() &&
                                context.read<AppState>().config.pixApiHabilitada
                            ? Icons.qr_code_2
                            : Icons.save_outlined,
                        size: 20,
                      ),
                label: Text(
                  _salvando
                      ? 'Salvando...'
                      : (_tipo == 'pedido' &&
                              _isFormaPix() &&
                              context.read<AppState>().config.pixApiHabilitada
                          ? 'Gerar Pix'
                          : 'Salvar'),
                ),
                style: btnStyle(Brand.green),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---- Widgets utilitários ----------------------------------------------
  String _dataHoraAgora() {
    final n = DateTime.now();
    String d(int v) => v.toString().padLeft(2, '0');
    return '${d(n.day)}/${d(n.month)}/${n.year} ${d(n.hour)}:${d(n.minute)}';
  }

  String _fmtData(DateTime d) {
    String p(int v) => v.toString().padLeft(2, '0');
    return '${p(d.day)}/${p(d.month)}/${d.year}';
  }

  /// Prévia dos vencimentos a partir da tabela de prazo selecionada
  /// (hoje + cada dia), exibidos de 2 em 2: "1ª — 27/08/2026   2ª — ...".
  Widget _vencimentosPreview() {
    final dias = _diasEfetivos();
    if (dias.isEmpty) return const SizedBox.shrink();

    final hoje = DateTime.now();
    final itens = <Widget>[];
    for (var i = 0; i < dias.length; i++) {
      final venc = hoje.add(Duration(days: dias[i]));
      itens.add(Text('${i + 1}ª — ${_fmtData(venc)}',
          style: TextStyle(
              fontSize: 13 + Brand.textBump01cm, fontWeight: FontWeight.w600, color: Color(0xFF37474F))));
    }

    final linhas = <Widget>[];
    for (var i = 0; i < itens.length; i += 2) {
      linhas.add(Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Row(
          children: [
            Expanded(child: itens[i]),
            Expanded(child: i + 1 < itens.length ? itens[i + 1] : const SizedBox()),
          ],
        ),
      ));
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
        decoration: BoxDecoration(
          color: const Color(0xFFF1F6FB),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFFCBD5E1)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.only(bottom: 6),
              child: Text('Vencimentos',
                  style: TextStyle(fontSize: 11 + Brand.textBump01cm, fontWeight: FontWeight.w700, color: Brand.blue)),
            ),
            ...linhas,
          ],
        ),
      ),
    );
  }

  // ---- Componentes do redesign (cards / campos / info tiles) -------------
  Widget _filialCard(String nome) {
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: Brand.blue,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          const Icon(Icons.storefront_outlined, color: Colors.white, size: 18),
          const SizedBox(width: 8),
          Text('Filial',
              style: TextStyle(
                  fontSize: 11 + Brand.textBump01cm,
                  fontWeight: FontWeight.w500,
                  color: Colors.white70)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(nome,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: TextStyle(
                    fontSize: 13 + Brand.textBump01cm,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                    height: 1.1)),
          ),
        ],
      ),
    );
  }

  Widget _pedidoNumeroCard() {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Row(
        children: [
          Icon(Icons.tag_outlined, size: 16, color: Brand.blue.withValues(alpha: 0.85)),
          const SizedBox(width: 8),
          Text('Nº do pedido',
              style: TextStyle(
                  fontSize: 12 + Brand.textBump01cm,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF64748B))),
          const Spacer(),
          Flexible(
            child: Text('Gerado na sincronização',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: TextStyle(
                    fontSize: 12 + Brand.textBump01cm,
                    fontWeight: FontWeight.w500,
                    color: Color(0xFF94A3B8),
                    fontStyle: FontStyle.italic)),
          ),
        ],
      ),
    );
  }

  Widget _clienteCard({double? limite}) {
    if (_cliente == null) {
      return _field(
        'Cliente *',
        _selectorBox(
          texto: 'Selecionar cliente',
          icon: Icons.person_add_alt_1_rounded,
          onTap: _somenteLeitura ? null : _selecionarCliente,
        ),
      );
    }

    final nome = (_cliente!['nome_razao'] ?? 'Cliente').toString();
    final codigo = (_cliente!['codigo'] ?? '').toString().trim();
    final doc = (_cliente!['cpf_cnpj'] ?? '').toString().trim();
    final aberto = (_cliente!['total_aberto'] as num?)?.toDouble() ?? 0;
    final vencido = (_cliente!['total_vencido'] as num?)?.toDouble() ?? 0;
    final atrasado = vencido > 0.009;
    final temLimite = limite != null && limite > 0;
    final disp = temLimite ? (limite! - aberto).clamp(0.0, double.infinity) : null;

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: _somenteLeitura ? null : _selecionarCliente,
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(nome,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 13.5 + Brand.textBump01cm,
                              fontWeight: FontWeight.w700,
                              color: const Color(0xFF0F172A),
                              height: 1.15)),
                      Text.rich(
                        TextSpan(
                          style: TextStyle(
                            fontSize: 11.5 + Brand.textBump01cm,
                            color: const Color(0xFF64748B),
                            height: 1.25,
                          ),
                          children: [
                            if (codigo.isNotEmpty)
                              TextSpan(text: 'Cód. $codigo'),
                            if (temLimite) ...[
                              if (codigo.isNotEmpty) const TextSpan(text: ' · '),
                              TextSpan(text: 'Limite ${brMoney(limite)}'),
                              TextSpan(text: ' · Disp. ${brMoney(disp!)}'),
                            ],
                            if (doc.isNotEmpty) ...[
                              if (codigo.isNotEmpty || temLimite)
                                const TextSpan(text: ' · '),
                              TextSpan(text: doc),
                            ],
                            if (atrasado) ...[
                              if (codigo.isNotEmpty || temLimite || doc.isNotEmpty)
                                const TextSpan(text: ' · '),
                              TextSpan(
                                text: 'Ex. ${brMoney(vencido)}',
                                style: const TextStyle(
                                  color: Color(0xFFDC2626),
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ],
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                if (!_somenteLeitura)
                  const Icon(Icons.edit_outlined, color: Color(0xFF94A3B8), size: 18),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _enderecoCard() {
    if (_cliente == null) {
      return _infoTile(
        icon: Icons.place_outlined,
        label: 'Endereço de entrega',
        value: 'Selecione o cliente',
        muted: true,
      );
    }

    final rua = [
      _cliente!['endereco'],
      _cliente!['numero'],
    ].where((e) => (e ?? '').toString().trim().isNotEmpty).join(', ');
    final bairro = (_cliente!['bairro'] ?? '').toString().trim();
    final cidade = (_cliente!['cidade_nome'] ?? '').toString().trim();
    final uf = (_cliente!['uf'] ?? '').toString().trim().toUpperCase();
    final linhas = <String>[
      if (rua.isNotEmpty) rua,
      if (bairro.isNotEmpty) bairro,
      if (cidade.isNotEmpty || uf.isNotEmpty) [cidade, uf].where((e) => e.isNotEmpty).join(' — '),
    ];

    if (linhas.isEmpty) {
      return _infoTile(
        icon: Icons.place_outlined,
        label: 'Endereço de entrega',
        value: 'Sem endereço cadastrado',
        muted: true,
      );
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 1),
            child: Icon(Icons.place_outlined, size: 16, color: Color(0xFF64748B)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < linhas.length; i++)
                  Text(linhas[i],
                      style: TextStyle(
                          fontSize: (i == 0 ? 13 : 12) + Brand.textBump01cm,
                          fontWeight: i == 0 ? FontWeight.w600 : FontWeight.w400,
                          color: i == 0 ? const Color(0xFF1E293B) : const Color(0xFF64748B),
                          height: 1.25)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _section({
    required IconData icon,
    required String titulo,
    required List<Widget> filhos,
    Widget? trailing,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(color: Color(0xFFE2E8F0))),
            ),
            child: Row(
              children: [
                Icon(icon, size: 16, color: Brand.blue),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(titulo.toUpperCase(),
                      style: TextStyle(
                          fontSize: 11 + Brand.textBump01cm,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.6,
                          color: Color(0xFF334155))),
                ),
                if (trailing != null) trailing,
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: filhos,
            ),
          ),
        ],
      ),
    );
  }

  Widget _fieldCaption(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 3),
        child: Text(t,
            style: TextStyle(
                fontSize: 11 + Brand.textBump01cm,
                fontWeight: FontWeight.w600,
                color: const Color(0xFF64748B))),
      );

  Widget _field(String caption, Widget control, {Widget? trailing}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          trailing == null
              ? _fieldCaption(caption)
              : Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [_fieldCaption(caption), Padding(padding: const EdgeInsets.only(bottom: 3), child: trailing)],
                ),
          control,
        ],
      ),
    );
  }

  Widget _infoTile({required IconData icon, required String label, required String value, bool muted = false}) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: muted ? const Color(0xFF94A3B8) : const Color(0xFF64748B)),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 10 + Brand.textBump01cm,
                        fontWeight: FontWeight.w600,
                        color: const Color(0xFF94A3B8))),
                Text(value,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 13 + Brand.textBump01cm,
                        fontWeight: FontWeight.w600,
                        color: muted ? const Color(0xFF94A3B8) : const Color(0xFF0F172A),
                        height: 1.15)),
              ],
            ),
          ),
        ],
      ),
    );
  }


  Widget _tituloSecao(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 6, top: 2),
        child: Text(t.toUpperCase(),
            style: TextStyle(
                fontSize: 11 + Brand.textBump01cm,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.6,
                color: Color(0xFF334155))),
      );

  Widget _selectorBox({
    required String texto,
    required IconData icon,
    VoidCallback? onTap,
    bool destaque = false,
  }) {
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFCBD5E1)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(texto,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 14 + Brand.textBump01cm,
                        fontWeight: destaque ? FontWeight.w700 : FontWeight.w400,
                        color: destaque ? Colors.black87 : Colors.black54)),
              ),
              Icon(icon, color: Brand.blue, size: 22),
            ],
          ),
        ),
      ),
    );
  }

  Widget _dropdown<T>({
    required T value,
    required Map<T, String> items,
    required ValueChanged<T?> onChanged,
    String? hint,
    bool enabled = true,
  }) {
    final values = items.keys.toList();
    final safeValue = values.contains(value) ? value : null;
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: enabled ? Colors.white : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFCBD5E1)),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: safeValue,
          isExpanded: true,
          isDense: true,
          icon: Icon(
            Icons.arrow_drop_down,
            size: 22,
            color: enabled ? null : const Color(0xFF94A3B8),
          ),
          style: TextStyle(
            fontSize: 14 + Brand.textBump01cm,
            fontWeight: FontWeight.w700,
            color: enabled ? const Color(0xFF1E293B) : const Color(0xFF64748B),
          ),
          hint: Text(hint ?? 'Selecione',
              style: TextStyle(fontSize: 14 + Brand.textBump01cm, color: Colors.black.withValues(alpha: 0.45))),
          items: [
            for (final entry in items.entries)
              DropdownMenuItem<T>(
                value: entry.key,
                child: Text(entry.value, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: enabled ? onChanged : null,
        ),
      ),
    );
  }

  Widget _campoTexto(
    TextEditingController c, {
    String? label,
    String? hint,
    String? prefix,
    TextInputType? teclado,
    ValueChanged<String>? onChanged,
    bool enabled = true,
    bool caixaAlta = true,
  }) {
    final isNumeric = teclado == TextInputType.number ||
        teclado == const TextInputType.numberWithOptions(decimal: true) ||
        teclado == const TextInputType.numberWithOptions(decimal: true, signed: true);
    return TextField(
      controller: c,
      keyboardType: teclado,
      onChanged: onChanged,
      enabled: enabled,
      textCapitalization: caixaAlta && !isNumeric ? TextCapitalization.characters : TextCapitalization.none,
      inputFormatters: caixaAlta && !isNumeric ? withUpperCase() : null,
      style: TextStyle(fontSize: 14 + Brand.textBump01cm, fontWeight: FontWeight.w600),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        hintStyle: TextStyle(
          fontSize: 14 + Brand.textBump01cm,
          fontWeight: FontWeight.w400,
          color: const Color(0xFF94A3B8).withValues(alpha: 0.55),
        ),
        prefixText: prefix,
        isDense: true,
        filled: true,
        fillColor: enabled ? Colors.white : const Color(0xFFF8FAFC),
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Brand.blue, width: 1.4),
        ),
      ),
    );
  }

  Widget _resumoRow(String label, String valor, {bool destaque = false, Color? valorColor, bool compacto = false}) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: compacto ? 1.5 : 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Expanded(
            child: Text(label,
                style: TextStyle(
                    fontWeight: destaque ? FontWeight.w700 : FontWeight.w500,
                    fontSize: (destaque ? (compacto ? 13 : 14) : (compacto ? 12 : 13)) + Brand.textBump01cm,
                    color: destaque ? const Color(0xFF0F172A) : const Color(0xFF64748B),
                    height: 1.2)),
          ),
          const SizedBox(width: 8),
          Text(valor,
              style: TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: (destaque ? (compacto ? 14 : 15) : (compacto ? 12 : 13)) + Brand.textBump01cm,
                  color: valorColor ?? (destaque ? Brand.green : const Color(0xFF0F172A)),
                  height: 1.2)),
        ],
      ),
    );
  }
}

class _ItemListaTile extends StatelessWidget {
  const _ItemListaTile({
    super.key,
    required this.indice,
    required this.item,
    this.onTap,
    this.onRemove,
    this.somenteLeitura = false,
  });

  final int indice;
  final _ItemPedido item;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;
  final bool somenteLeitura;

  String _fmtQtd(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2).replaceAll('.', ',');

  @override
  Widget build(BuildContext context) {
    final temDesconto = item.desconto > 0;

    return Material(
      color: Colors.white,
      clipBehavior: Clip.antiAlias,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Brand.blue.withValues(alpha: 0.12)),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: EdgeInsets.fromLTRB(10, 4, somenteLeitura ? 10 : 2, 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 26,
                height: 26,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [Brand.blue.withValues(alpha: 0.18), Brand.blue.withValues(alpha: 0.08)],
                  ),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text('$indice',
                    style: TextStyle(fontWeight: FontWeight.w800, color: Brand.blue, fontSize: 11 + Brand.textBump01cm)),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(item.descricao,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13 + Brand.textBump01cm, height: 1.2)),
                    const SizedBox(height: 1),
                    Text(
                      '${_fmtQtd(item.quantidade)} × ${brMoney(item.precoUnitario)}'
                      '${temDesconto ? '  •  desc. ${brMoney(item.desconto)}' : ''}',
                      style: TextStyle(fontSize: 11 + Brand.textBump01cm, color: Colors.black.withValues(alpha: 0.45)),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(brMoney(item.total),
                      style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14 + Brand.textBump01cm, color: Brand.green)),
                  if (temDesconto)
                    Text(brMoney(item.bruto),
                        style: TextStyle(
                            fontSize: 10 + Brand.textBump01cm,
                            color: Colors.black.withValues(alpha: 0.35),
                            decoration: TextDecoration.lineThrough)),
                ],
              ),
              if (!somenteLeitura) ...[
                Icon(Icons.chevron_right_rounded, size: 20, color: Colors.black.withValues(alpha: 0.25)),
                IconButton(
                  padding: EdgeInsets.zero,
                  style: IconButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(40, 36),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.standard,
                  ),
                  constraints: const BoxConstraints.tightFor(width: 40, height: 36),
                  icon: const Icon(Icons.delete_outline_rounded, size: 24),
                  color: Colors.redAccent,
                  onPressed: onRemove,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ItemFormSheet extends StatefulWidget {
  const _ItemFormSheet({
    required this.productId,
    required this.descricao,
    required this.precoUnitario,
    this.precoOriginal,
    this.quantidadeInicial = 1,
    this.descontoPctInicial = 0,
    this.descontoValorInicial = 0,
    this.descontoEmReais = false,
    this.descontoLinhaFixa = false,
    this.descontoReaisModo = descontoReaisModoUnitario,
    this.permitirAlterarPreco = false,
    this.confirmLabel = 'Incluir item',
    this.produto,
    this.listaPreco,
    this.tabelaNivel,
    this.priceTableId,
  });

  final int productId;
  final String descricao;
  final double precoUnitario;

  /// Catálogo/tabela salvo anteriormente (edição de item com preço negociado).
  final double? precoOriginal;
  final double quantidadeInicial;
  final double descontoPctInicial;
  final double descontoValorInicial;

  /// true quando o R$ gravado é por unidade (não o espelho do modo %).
  final bool descontoEmReais;

  /// true quando o R$ gravado é o total fixo da linha.
  final bool descontoLinhaFixa;

  /// Parâmetro da empresa: unitario ou linha. Só vale para digitação nova em R$.
  final String descontoReaisModo;

  /// Parâmetro da empresa: permite digitar o preço unitário nesta venda.
  final bool permitirAlterarPreco;
  final String confirmLabel;
  final Map<String, dynamic>? produto;
  final Map<String, dynamic>? listaPreco;

  /// Nível confirmado da Tab. Preço (trava o preço na Precificação desse nível).
  final String? tabelaNivel;
  final int? priceTableId;

  @override
  State<_ItemFormSheet> createState() => _ItemFormSheetState();
}

class _ItemFormSheetState extends State<_ItemFormSheet> {
  late final TextEditingController _qtd;
  late final TextEditingController _descPct;
  late final TextEditingController _descValor;
  late final TextEditingController _preco;
  late double _precoUnitario;
  late double _precoCatalogo;
  bool _precoManual = false;
  bool _sincDesc = false;
  bool _sincPreco = false;

  /// null: modo %. unitario: R$ por unidade. linha: R$ fixo da linha.
  String? _reaisModo;

  bool get _modoUnitario => _reaisModo == descontoReaisModoUnitario;

  bool get _modoLinha => _reaisModo == descontoReaisModoLinha;

  String _fmtNum(double v) => v.toStringAsFixed(2).replaceAll('.', ',');

  String _fmtQtd(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2).replaceAll('.', ',');

  @override
  void initState() {
    super.initState();
    _precoUnitario = widget.precoUnitario;
    _precoCatalogo = widget.precoOriginal ?? widget.precoUnitario;
    if (widget.precoOriginal != null &&
        (widget.precoOriginal! - widget.precoUnitario).abs() > 0.009) {
      _precoManual = true;
    }
    if (widget.descontoEmReais) {
      _reaisModo = descontoReaisModoUnitario;
    } else if (widget.descontoLinhaFixa) {
      _reaisModo = descontoReaisModoLinha;
    }
    _qtd = TextEditingController(text: _fmtQtd(widget.quantidadeInicial));
    _descPct = TextEditingController(text: _fmtNum(widget.descontoPctInicial));
    _descValor = TextEditingController(text: _fmtNum(widget.descontoValorInicial));
    _preco = TextEditingController(text: _fmtNum(_precoUnitario));
  }

  @override
  void dispose() {
    _qtd.dispose();
    _descPct.dispose();
    _descValor.dispose();
    _preco.dispose();
    super.dispose();
  }

  double _parseNum(String s) => parseBrNumber(s);

  double get _quantidade => _parseNum(_qtd.text).clamp(0.001, 999999.0).toDouble();

  double get _bruto => _quantidade * _precoUnitario;

  Future<void> _atualizarPrecoPorQtd() async {
    // Preço digitado pelo vendedor não deve ser sobrescrito pela tabela/qtd.
    if (_precoManual) return;

    final produto = widget.produto;
    if (produto == null) return;
    // Tab. Preço: preço fixo do nível escolhido (não muda com qtd. atacado).
    if (widget.tabelaNivel != null && widget.tabelaNivel!.isNotEmpty) {
      final novo = ProductPreco.precoDoNivel(produto, widget.tabelaNivel!);
      if (!mounted) return;
      if ((novo - _precoUnitario).abs() > 0.0001) {
        _aplicarPrecoCatalogo(novo);
      }
      return;
    }
    final novo = await ProductPreco.resolve(
      produto,
      listaPreco: widget.listaPreco,
      quantidade: _quantidade,
    );
    if (!mounted) return;
    if ((novo - _precoUnitario).abs() > 0.0001) {
      _aplicarPrecoCatalogo(novo);
    }
  }

  void _aplicarPrecoCatalogo(double novo) {
    _precoCatalogo = novo;
    setState(() => _precoUnitario = novo);
    _sincPreco = true;
    _preco.text = _fmtNum(novo);
    _sincPreco = false;
    if (_modoUnitario) {
      _espelharPercentualDoUnitario();
      setState(() {});
    } else if (_modoLinha) {
      _espelharPercentualDaLinha();
      setState(() {});
    } else {
      _syncFromPct();
    }
  }

  void _onPrecoChanged(String raw) {
    if (_sincPreco || !widget.permitirAlterarPreco) return;
    final novo = _parseNum(raw);
    if (novo <= 0) {
      setState(() {
        _precoManual = true;
        _precoUnitario = 0;
      });
      return;
    }
    setState(() {
      _precoManual = true;
      _precoUnitario = novo;
    });
    if (_modoUnitario) {
      _espelharPercentualDoUnitario();
      setState(() {});
    } else if (_modoLinha) {
      _espelharPercentualDaLinha();
      setState(() {});
    } else {
      _syncFromPct();
    }
  }

  double get _desconto {
    if (_modoUnitario) {
      return descontoLinhaReais(
        valorDigitado: _parseNum(_descValor.text),
        quantidade: _quantidade,
        precoUnitario: _precoUnitario,
      );
    }
    if (_modoLinha) {
      return descontoLinhaValorInformado(_parseNum(_descValor.text), _bruto);
    }
    final pct = _parseNum(_descPct.text);
    if (pct > 0) return descontoLinhaPercentual(_bruto, pct);
    return _parseNum(_descValor.text).clamp(0.0, _bruto).toDouble();
  }

  void _syncFromPct() {
    if (_sincDesc) return;
    _sincDesc = true;
    _reaisModo = null;
    final pct = _parseNum(_descPct.text);
    _descValor.text = _fmtNum((pct > 0 ? _bruto * pct / 100 : 0.0).toDouble());
    _sincDesc = false;
    setState(() {});
  }

  void _escreverPctDoUnitario() {
    final linha = descontoLinhaReais(
      valorDigitado: _parseNum(_descValor.text),
      quantidade: _quantidade,
      precoUnitario: _precoUnitario,
    );
    final pct = _bruto > 0 ? (linha / _bruto * 100.0).clamp(0.0, 100.0) : 0.0;
    _descPct.text = _fmtNum(pct.toDouble());
  }

  void _escreverPctDaLinha() {
    var valor = _parseNum(_descValor.text);
    if (_bruto > 0 && valor > _bruto) {
      valor = _bruto;
      _descValor.text = _fmtNum(valor);
    }
    final pct = _bruto > 0 ? (valor / _bruto * 100.0).clamp(0.0, 100.0) : 0.0;
    _descPct.text = _fmtNum(pct.toDouble());
  }

  void _espelharPercentualDoUnitario() {
    if (_sincDesc) return;
    _sincDesc = true;
    _escreverPctDoUnitario();
    _sincDesc = false;
  }

  void _espelharPercentualDaLinha() {
    if (_sincDesc) return;
    _sincDesc = true;
    _escreverPctDaLinha();
    _sincDesc = false;
  }

  void _syncFromValor() {
    if (_sincDesc) return;
    _sincDesc = true;
    _reaisModo = normalizarDescontoReaisItemModo(widget.descontoReaisModo);
    if (_modoLinha) {
      _escreverPctDaLinha();
    } else {
      _escreverPctDoUnitario();
    }
    _sincDesc = false;
    setState(() {});
  }

  /// Passo do campo R$ enquanto ele ainda espelha o total da linha do modo %.
  void _syncLinhaParaPercentual() {
    if (_sincDesc) return;
    _sincDesc = true;
    _reaisModo = null;
    final valor = _parseNum(_descValor.text).clamp(0.0, _bruto).toDouble();
    final pct = _bruto > 0 ? (valor / _bruto * 100.0).clamp(0.0, 100.0) : 0.0;
    _descPct.text = _fmtNum(pct);
    _sincDesc = false;
    setState(() {});
  }

  void _reagirQuantidade() {
    if (_modoUnitario) {
      _espelharPercentualDoUnitario();
      setState(() {});
    } else if (_modoLinha) {
      _espelharPercentualDaLinha();
      setState(() {});
    } else {
      _syncFromPct();
    }
    _atualizarPrecoPorQtd();
  }

  void _alterarQtd(double delta) {
    final nova = (_parseNum(_qtd.text) + delta).clamp(0.001, 999999.0).toDouble();
    _qtd.text = _fmtQtd(nova);
    _reagirQuantidade();
  }

  void _alterarDescPct(double delta) {
    final nova = (_parseNum(_descPct.text) + delta).clamp(0.0, 100.0).toDouble();
    _descPct.text = _fmtNum(nova);
    _syncFromPct();
    setState(() {});
  }

  void _alterarDescValor(double delta) {
    if (_modoUnitario) {
      final teto = _precoUnitario > 0 ? _precoUnitario : _bruto;
      final nova = (_parseNum(_descValor.text) + delta).clamp(0.0, teto).toDouble();
      _descValor.text = _fmtNum(nova);
      _syncFromValor();
      return;
    }
    if (_modoLinha) {
      final nova = (_parseNum(_descValor.text) + delta).clamp(0.0, _bruto).toDouble();
      _descValor.text = _fmtNum(nova);
      _espelharPercentualDaLinha();
      setState(() {});
      return;
    }
    final nova = (_parseNum(_descValor.text) + delta).clamp(0.0, _bruto).toDouble();
    _descValor.text = _fmtNum(nova);
    _syncLinhaParaPercentual();
  }

  Widget _stepBtn(IconData icon, VoidCallback onTap) {
    return Material(
      color: Brand.blue.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: SizedBox(
          width: 40,
          height: 48,
          child: Icon(icon, size: 20, color: Brand.blue),
        ),
      ),
    );
  }

  /// Seleciona todo o valor ao entrar no campo (toque/clique), para a digitação
  /// substituir o conteúdo. Não roda durante a digitação nem pelos botões +/-.
  void _selecionarConteudoAoEntrar(TextEditingController controller) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      controller.selection = TextSelection(
        baseOffset: 0,
        extentOffset: controller.text.length,
      );
    });
  }

  void _confirmar() {
    final qtd = _quantidade;
    if (qtd <= 0) return;

    final precoInformado = widget.permitirAlterarPreco ? _parseNum(_preco.text) : _precoUnitario;
    if (precoInformado <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Informe um preço unitário válido.')),
      );
      return;
    }

    final precoFinal = dinheiroCentavos(precoInformado);
    final original = (_precoManual ||
            (widget.precoOriginal != null &&
                (widget.precoOriginal! - precoFinal).abs() > 0.009))
        ? dinheiroCentavos(_precoCatalogo)
        : null;
    final precoOriginalEnvio =
        original != null && (original - precoFinal).abs() > 0.009 ? original : null;

    final pct = _parseNum(_descPct.text);
    final valorCampo = _parseNum(_descValor.text);
    final nivel = widget.tabelaNivel;
    final tableId = widget.priceTableId;
    final _ItemPedido item;
    if (_modoUnitario) {
      final unit = descontoUnitarioAplicado(valorCampo, precoFinal);
      item = _ItemPedido(
        productId: widget.productId,
        descricao: widget.descricao,
        quantidade: qtd,
        precoUnitario: precoFinal,
        descontoUnitario: unit > 0 ? unit : null,
        priceTableId: tableId,
        tabelaNivel: nivel,
        precoOriginal: precoOriginalEnvio,
      );
    } else if (_modoLinha) {
      final linha = descontoLinhaValorInformado(valorCampo, qtd * precoFinal);
      item = _ItemPedido(
        productId: widget.productId,
        descricao: widget.descricao,
        quantidade: qtd,
        precoUnitario: precoFinal,
        desconto: linha,
        descontoLinhaFixa: linha > 0,
        priceTableId: tableId,
        tabelaNivel: nivel,
        precoOriginal: precoOriginalEnvio,
      );
    } else {
      item = _ItemPedido(
        productId: widget.productId,
        descricao: widget.descricao,
        quantidade: qtd,
        precoUnitario: precoFinal,
        descontoPercentual: pct > 0 ? pct : null,
        desconto: pct > 0 ? 0 : valorCampo,
        priceTableId: tableId,
        tabelaNivel: nivel,
        precoOriginal: precoOriginalEnvio,
      );
    }

    Navigator.pop(context, item);
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    // A barra de navegação fica oculta (main.dart) e reaparece por cima do app
    // sem refletir em viewPadding; systemGestureInsets cobre essa faixa mesmo oculta.
    final barraSistema = math.max(
      MediaQuery.viewPaddingOf(context).bottom,
      MediaQuery.systemGestureInsetsOf(context).bottom,
    );
    final reservaBarra = math.max(0.0, barraSistema - bottom);

    return Padding(
      padding: EdgeInsets.only(bottom: bottom),
      child: SafeArea(
        top: false,
        minimum: EdgeInsets.only(bottom: reservaBarra),
        child: Container(
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(widget.descricao,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15 + Brand.textBump01cm)),
                    ),
                    IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close_rounded)),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: widget.permitirAlterarPreco
                      ? TextField(
                          controller: _preco,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 18,
                            color: Brand.blue,
                            height: 24 / 18,
                          ),
                          decoration: const InputDecoration(
                            labelText: 'Preço unitário',
                            prefixText: 'R\$ ',
                            filled: true,
                            isDense: true,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.all(Radius.circular(12)),
                            ),
                          ),
                          onTap: () => _selecionarConteudoAoEntrar(_preco),
                          onChanged: _onPrecoChanged,
                        )
                      : Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            Text(
                              brMoney(_precoUnitario),
                              style: TextStyle(fontWeight: FontWeight.w800, color: Brand.blue),
                            ),
                          ],
                        ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    _stepBtn(Icons.remove_rounded, () => _alterarQtd(-1)),
                    Expanded(
                      child: TextField(
                        controller: _qtd,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        textAlign: TextAlign.center,
                        // Altura de linha fixa em 24px (padrão M3) para não alterar a altura do campo.
                        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600, height: 24 / 18),
                        decoration: const InputDecoration(
                          labelText: 'Quantidade',
                          filled: true,
                          border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
                        ),
                        onTap: () => _selecionarConteudoAoEntrar(_qtd),
                        onChanged: (_) => _reagirQuantidade(),
                      ),
                    ),
                    _stepBtn(Icons.add_rounded, () => _alterarQtd(1)),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          _stepBtn(Icons.remove_rounded, () => _alterarDescPct(-1)),
                          Expanded(
                            child: TextField(
                              controller: _descPct,
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              textAlign: TextAlign.center,
                              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600, height: 24 / 17),
                              decoration: const InputDecoration(
                                labelText: 'Desconto %',
                                suffixText: '%',
                                suffixStyle: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, height: 24 / 17),
                                filled: true,
                                border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
                              ),
                              onTap: () => _selecionarConteudoAoEntrar(_descPct),
                              onChanged: (_) => _syncFromPct(),
                            ),
                          ),
                          _stepBtn(Icons.add_rounded, () => _alterarDescPct(1)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Row(
                        children: [
                          _stepBtn(Icons.remove_rounded, () => _alterarDescValor(-1)),
                          Expanded(
                            child: TextField(
                              controller: _descValor,
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              textAlign: TextAlign.center,
                              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600, height: 24 / 17),
                              decoration: InputDecoration(
                                labelText: normalizarDescontoReaisItemModo(widget.descontoReaisModo) ==
                                        descontoReaisModoLinha
                                    ? 'Desconto R\$'
                                    : 'Desconto R\$/un',
                                filled: true,
                                border: const OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
                              ),
                              onTap: () => _selecionarConteudoAoEntrar(_descValor),
                              onChanged: (_) => _syncFromValor(),
                            ),
                          ),
                          _stepBtn(Icons.add_rounded, () => _alterarDescValor(1)),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('Total do item: ${brMoney(_bruto - _desconto)}',
                        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, height: 20 / 17, color: Brand.green)),
                  ],
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: _confirmar,
                  icon: const Icon(Icons.check_rounded),
                  label: Text(widget.confirmLabel),
                  style: FilledButton.styleFrom(
                    backgroundColor: Brand.green,
                    minimumSize: const Size.fromHeight(48),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Sheet de busca genérica em uma tabela local (clientes/produtos).
class _BuscaSheet extends StatefulWidget {
  const _BuscaSheet({
    required this.tabela,
    required this.titulo,
    required this.campoNome,
    this.listaPreco,
  });

  final String tabela;
  final String titulo;
  final String campoNome;
  final Map<String, dynamic>? listaPreco;

  @override
  State<_BuscaSheet> createState() => _BuscaSheetState();
}

class _BuscaSheetState extends State<_BuscaSheet> {
  final _db = LocalDb.instance;
  final _buscaCtrl = TextEditingController();
  final _buscaFocus = FocusNode();
  List<Map<String, dynamic>> _rows = [];
  List<String> _grupos = [];
  String _termo = '';
  String? _grupoSel; // null = Todos

  bool get _isProdutos => widget.tabela == 'products';

  @override
  void initState() {
    super.initState();
    if (_isProdutos) _carregarGrupos();
    _buscar();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _buscaFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _buscaCtrl.dispose();
    _buscaFocus.dispose();
    super.dispose();
  }

  Future<void> _escanearBarras() async {
    final codigo = await escanearCodigoBarras(context);
    if (!mounted || codigo == null || codigo.isEmpty) return;

    _buscaCtrl.text = codigo;
    _termo = codigo;
    await _buscar();

    // Match exato de código de barras → seleciona direto.
    Map<String, dynamic>? exato;
    for (final r in _rows) {
      final barras = (r['codigo_barras'] ?? '').toString().trim();
      final cod = (r['codigo'] ?? '').toString().trim();
      if (barras == codigo || cod == codigo) {
        exato = r;
        break;
      }
    }
    if (exato != null && mounted) {
      Navigator.pop(context, exato);
    }
  }

  Future<void> _carregarGrupos() async {
    // Só cadastro de Grupos do ERP (sync → tabela grupos). Sem fallback em products.
    var nomes = <String>[];
    try {
      final rows = await _db.query(
        "SELECT nome FROM grupos WHERE ativo = 1 AND mostrar_no_app = 1 "
        "AND nome IS NOT NULL AND TRIM(nome) <> '' ORDER BY nome",
      );
      nomes = rows
          .map((r) => (r['nome'] ?? '').toString().trim())
          .where((g) => g.isNotEmpty)
          .toList();
    } catch (_) {
      nomes = [];
    }

    if (!mounted) return;
    setState(() {
      _grupos = nomes;
      if (_grupoSel != null && !_grupos.contains(_grupoSel)) {
        _grupoSel = null;
      }
    });
  }

  Future<void> _buscar() async {
    List<Map<String, dynamic>> rows;
    if (_isProdutos) {
      final f = ProdutoBusca.filtro(_termo, grupo: _grupoSel);
      rows = await _db.query(
        'SELECT * FROM products WHERE ${f.whereExtra} ORDER BY ${f.orderBy} LIMIT 100',
        f.args,
      );
    } else {
      final config = context.read<AppState>().config;
      final vendedorId = config.vendedorId;
      final verTodos = config.verTodosClientes;
      if (widget.tabela == 'customers') {
        final f = ClienteBusca.filtro(_termo, alias: 'c.');
        rows = await _db.query(
          "SELECT c.*, "
          "COALESCE((SELECT SUM(f.saldo) FROM financeiro f "
          "  WHERE f.cliente_id = c.id AND f.saldo > 0), 0) AS total_aberto, "
          "COALESCE((SELECT SUM(f.saldo) FROM financeiro f "
          "  WHERE f.cliente_id = c.id AND f.saldo > 0 AND f.vencimento < date('now','localtime')), 0) AS total_vencido "
          "FROM customers c WHERE c.ativo = 1 AND ${FvCarteira.sqlEquals(vendedorId, column: 'c.vendedor_fv_id', verTodos: verTodos)} "
          "AND ${f.whereMatch} "
          'ORDER BY ${f.orderBy} LIMIT 60',
          [...FvCarteira.args(vendedorId, verTodos: verTodos), ...f.args],
        );
      } else {
        final like = '%${_termo.trim().toUpperCase()}%';
        rows = await _db.query(
          'SELECT * FROM ${widget.tabela} WHERE ${widget.campoNome} LIKE ? OR codigo LIKE ? ORDER BY ${widget.campoNome} LIMIT 60',
          [like, like],
        );
      }
    }
    if (mounted) setState(() => _rows = rows);
  }

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 1.0,
      minChildSize: 0.6,
      maxChildSize: 1.0,
      builder: (context, controller) {
        return Container(
          decoration: const BoxDecoration(
            color: Brand.bg,
            borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              children: [
                Container(
                  margin: const EdgeInsets.only(top: 8, bottom: 2),
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(color: Colors.black26, borderRadius: BorderRadius.circular(2)),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 6, 2),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(widget.titulo,
                                style: TextStyle(fontSize: 16 + Brand.textBump01cm, fontWeight: FontWeight.w700)),
                            if (_isProdutos) ...[
                              const SizedBox(height: 2),
                              Builder(
                                builder: (context) {
                                  final estoque = context.read<AppState>().config.estoqueNome.trim();
                                  final label = estoque.isEmpty ? 'Estoque não definido' : estoque;
                                  return Row(
                                    children: [
                                      Icon(
                                        Icons.inventory_2_outlined,
                                        size: 13,
                                        color: estoque.isEmpty ? Colors.black38 : Brand.blue,
                                      ),
                                      const SizedBox(width: 4),
                                      Flexible(
                                        child: Text(
                                          'Estoque: $label',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12 + Brand.textBump01cm,
                                            fontWeight: FontWeight.w600,
                                            color: estoque.isEmpty ? Colors.black45 : Brand.blue,
                                          ),
                                        ),
                                      ),
                                    ],
                                  );
                                },
                              ),
                            ],
                          ],
                        ),
                      ),
                      IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                  child: TextField(
                    controller: _buscaCtrl,
                    focusNode: _buscaFocus,
                    autofocus: true,
                    textInputAction: TextInputAction.search,
                    textCapitalization: TextCapitalization.characters,
                    inputFormatters: withUpperCase(),
                    decoration: InputDecoration(
                      hintText: 'Buscar...',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _isProdutos
                          ? IconButton(
                              tooltip: 'Escanear código de barras',
                              onPressed: _escanearBarras,
                              icon: const Icon(Icons.qr_code_scanner, color: Brand.blue),
                            )
                          : null,
                      filled: true,
                      fillColor: Colors.white,
                      isDense: true,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onChanged: (s) {
                      _termo = s;
                      _buscar();
                    },
                  ),
                ),
                if (_isProdutos && _grupos.isNotEmpty)
                  SizedBox(
                    height: 40,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      children: [
                        _chip('Todos', _grupoSel == null, () => setState(() {
                              _grupoSel = null;
                              _buscar();
                            })),
                        for (final g in _grupos)
                          _chip(g, _grupoSel == g, () => setState(() {
                                _grupoSel = g;
                                _buscar();
                              })),
                      ],
                    ),
                  ),
                const SizedBox(height: 4),
                Expanded(
                  child: _rows.isEmpty
                      ? const Center(child: Text('Nada encontrado.'))
                      : ListView.separated(
                          controller: controller,
                          padding: const EdgeInsets.fromLTRB(12, 2, 12, 10),
                          itemCount: _rows.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 4),
                          itemBuilder: (_, i) =>
                              _isProdutos ? _produtoItem(_rows[i]) : _clienteItem(_rows[i]),
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _chip(String label, bool sel, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label),
        selected: sel,
        onSelected: (_) => onTap(),
        selectedColor: Brand.blue,
        labelStyle: TextStyle(
            color: sel ? Colors.white : Colors.black87, fontWeight: FontWeight.w600, fontSize: 12.5 + Brand.textBump01cm),
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20), side: const BorderSide(color: Color(0xFFE2E8F0))),
      ),
    );
  }

  Widget _clienteItem(Map<String, dynamic> r) {
    final nome = (r[widget.campoNome] ?? '').toString();
    final codigo = (r['codigo'] ?? '').toString();
    final limite = (r['limite_credito'] as num?)?.toDouble() ?? 0;
    final aberto = (r['total_aberto'] as num?)?.toDouble() ?? 0;
    final vencido = (r['total_vencido'] as num?)?.toDouble() ?? 0;
    final atrasado = vencido > 0.009;
    final disp = limite > 0 ? (limite - aberto).clamp(0.0, double.infinity) : null;

    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => Navigator.pop(context, r),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                nome,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 13.5,
                  height: 1.15,
                  color: Color(0xFF0F172A),
                ),
              ),
              const SizedBox(height: 2),
              Text.rich(
                TextSpan(
                  style: const TextStyle(
                    color: Color(0xFF64748B),
                    fontSize: 11.5,
                    height: 1.2,
                  ),
                  children: [
                    if (codigo.isNotEmpty) TextSpan(text: 'Cód. $codigo'),
                    if (limite > 0) ...[
                      if (codigo.isNotEmpty) const TextSpan(text: ' · '),
                      TextSpan(text: 'Limite ${brMoney(limite)}'),
                      TextSpan(text: ' · Disp. ${brMoney(disp!)}'),
                    ],
                    if (atrasado) ...[
                      if (codigo.isNotEmpty || limite > 0)
                        const TextSpan(text: ' · '),
                      TextSpan(
                        text: 'Ex. ${brMoney(vencido)}',
                        style: const TextStyle(
                          color: Color(0xFFDC2626),
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _produtoItem(Map<String, dynamic> r) {
    final base = context.read<AppState>().config.baseUrl;
    final fotoUrl = produtoFotoUrl(base, r['foto_url']);
    final productId = (r['id'] as num?)?.toInt();
    final descricao = (r['descricao'] ?? '').toString();
    return ProdutoListCard(
      produto: r,
      baseUrl: base,
      listaPreco: widget.listaPreco,
      onTap: () => Navigator.pop(context, r),
      onFotoTap: () => abrirProdutoFoto(
        context,
        productId: productId,
        url: fotoUrl,
        titulo: descricao,
      ),
    );
  }
}
