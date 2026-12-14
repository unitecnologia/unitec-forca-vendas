import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../api/api_client.dart';
import '../config.dart';
import '../db/local_db.dart';
import '../log/app_log.dart';
import '../media/produto_foto_cache.dart';
import '../pricing/item_desconto.dart';
import 'reabertura_push_resultado.dart';

enum SyncStatus { idle, syncing, ok, offline, error }

/// Sync abortada porque o reset da base foi autorizado (nada mais é gravado).
class SyncInterrompida implements Exception {
  const SyncInterrompida();
}

/// Serviço de sincronização offline-first.
/// A cada ~30s (com jitter) faz PULL (delta + ETag) e PUSH (fila de pedidos).
class SyncService extends ChangeNotifier {
  SyncService(this.config, this.api);

  final AppConfig config;
  final ApiClient api;
  final LocalDb _db = LocalDb.instance;

  Timer? _timer;
  Future<void>? _inFlight;
  bool _repetirAoTerminar = false;
  SyncStatus status = SyncStatus.idle;
  String? lastError;
  DateTime? lastSyncAt;
  int pendingCount = 0;

  /// true enquanto um reset da base estiver em andamento: nenhuma sync roda.
  bool Function()? bloqueada;

  /// Consulta o ERP no início de cada ciclo. Retorna true quando há reset da
  /// base autorizado — o ciclo para antes de enviar ou baixar qualquer coisa.
  Future<bool> Function()? verificarReset;

  /// ERP recusou a sessão pelo vínculo do aparelho: o app encerra a sessão local.
  Future<void> Function(ApiException e)? sessaoRecusada;

  /// Edição local descartada porque o administrador liberou o bloqueio no ERP (avisa o vendedor).
  VoidCallback? edicaoLiberada;

  bool get _bloqueada => bloqueada?.call() ?? false;

  void _checarBloqueio() {
    if (_bloqueada) throw const SyncInterrompida();
  }

  /// Espera a sync em andamento terminar (ela para no próximo ponto de bloqueio).
  Future<void> aguardarOcioso({Duration timeout = const Duration(seconds: 60)}) async {
    final emAndamento = _inFlight;
    if (emAndamento != null) {
      await emAndamento.timeout(timeout);
    }
  }

  /// Zera o estado exibido na Home após o reset da base.
  void limparEstado() {
    status = SyncStatus.idle;
    lastError = null;
    lastSyncAt = null;
    pendingCount = 0;
    notifyListeners();
  }

  void start() {
    stop();
    if (_bloqueada) return;
    _restoreLastSync();
    // Primeira sync imediata, depois a cada 30s + jitter (0-5s) para os
    // aparelhos não baterem no servidor no mesmo instante.
    syncNow();
    _scheduleNext();
  }

  void _restoreLastSync() {
    final iso = config.lastSyncIso;
    if (iso == null || iso.isEmpty) return;
    lastSyncAt = DateTime.tryParse(iso);
    if (lastSyncAt != null) {
      status = SyncStatus.ok;
    }
  }

  void _scheduleNext() {
    final jitter = Duration(milliseconds: Random().nextInt(5000));
    _timer = Timer(const Duration(seconds: 30) + jitter, () async {
      if (_bloqueada) return;
      await syncNow();
      if (_bloqueada || _timer == null) return;
      _scheduleNext();
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> syncNow() async {
    if (!config.isLoggedIn || _bloqueada) return;
    final emAndamento = _inFlight;
    if (emAndamento != null) {
      // Pedido salvo durante um ciclo em andamento: sem isso ele só seria enviado no
      // próximo ciclo (~30s). Marca para repetir assim que o ciclo atual terminar.
      _repetirAoTerminar = true;
      return emAndamento;
    }
    _inFlight = _syncNowInternal();
    try {
      await _inFlight;
    } finally {
      _inFlight = null;
    }
    if (_repetirAoTerminar) {
      _repetirAoTerminar = false;
      await syncNow();
    }
  }

  Future<void> _syncNowInternal() async {
    final prev = status;
    status = SyncStatus.syncing;
    notifyListeners();
    try {
      final checarReset = verificarReset;
      if (checarReset != null && await checarReset()) {
        throw const SyncInterrompida();
      }
      _checarBloqueio();
      await _push().timeout(const Duration(seconds: 45));
      _checarBloqueio();
      await _pull().timeout(const Duration(seconds: 180));
      _checarBloqueio();
      pendingCount = await _db.pendingCount();
      lastSyncAt = DateTime.now();
      config.lastSyncIso = lastSyncAt!.toUtc().toIso8601String();
      await config.save();
      status = SyncStatus.ok;
      lastError = null;
      if (prev != SyncStatus.ok) {
        AppLog.instance.ok('sync', 'Sincronizado (pendentes: $pendingCount)');
      }
      // Completa cache local das fotos (funciona offline depois).
      unawaited(_cacheProdutoFotos());
    } on SyncInterrompida {
      status = SyncStatus.idle;
      lastError = null;
      AppLog.instance.warn('sync', 'Sincronização interrompida: reset da base autorizado');
    } on TimeoutException {
      status = SyncStatus.offline;
      lastError = 'Tempo esgotado — tente novamente';
      AppLog.instance.warn('sync', 'Timeout na sincronização');
    } on ApiException catch (e) {
      status = SyncStatus.error;
      lastError = e.message;
      AppLog.instance.error('sync', 'Falha: ${e.message}');
      if (e.isVinculoRecusado) {
        stop();
        final recusada = sessaoRecusada;
        if (recusada != null) await recusada(e);
      }
    } catch (e) {
      status = SyncStatus.offline;
      lastError = e.toString();
      AppLog.instance.warn('sync', 'Offline: ${e.toString()}');
    }
    notifyListeners();
  }

  Future<void> _pull() async {
    final etagRaw = await _db.getMeta('pull_etag');
    final etag = (etagRaw == null || etagRaw.isEmpty) ? null : etagRaw;
    final data = await api.pull(etag: etag);
    if (data == null) return; // 304 — nada mudou
    _checarBloqueio();

    // Pull completo (sem `since`): o servidor manda o conjunto inteiro de
    // títulos em aberto, então substituímos a tabela para que os já quitados
    // (que somem da lista) também sumam do app.
    final fullPull = data['since'] == null;

    final prod = (data['products'] as List?)?.length ?? 0;
    final cli = (data['customers'] as List?)?.length ?? 0;
    AppLog.instance.info('sync', 'Catálogo atualizado (produtos: $prod, clientes: $cli)');

    final meta = data['meta'];
    if (meta is Map) {
      final pixOn = meta['pix_api_habilitada'] == true;
      final todosClientes = meta['ver_todos_clientes'] == true;
      final modoReais = meta.containsKey('desconto_reais_item_modo')
          ? normalizarDescontoReaisItemModo(meta['desconto_reais_item_modo'])
          : null;
      var configChanged = false;
      if (config.pixApiHabilitada != pixOn) {
        config.pixApiHabilitada = pixOn;
        configChanged = true;
        AppLog.instance.info('sync', 'API PIX ${pixOn ? 'habilitada' : 'desabilitada'} (meta do pull)');
      }
      if (config.verTodosClientes != todosClientes) {
        config.verTodosClientes = todosClientes;
        configChanged = true;
        AppLog.instance.info(
          'sync',
          'Clientes: ${todosClientes ? 'todos (empresa)' : 'só carteira'}',
        );
      }
      if (meta.containsKey('alterar_preco_unitario')) {
        final alterarPreco = meta['alterar_preco_unitario'] == true;
        if (config.alterarPrecoUnitario != alterarPreco) {
          config.alterarPrecoUnitario = alterarPreco;
          configChanged = true;
          AppLog.instance.info(
            'sync',
            'Preço unitário: ${alterarPreco ? 'editável' : 'somente leitura'}',
          );
        }
      }
      // ERP antigo não envia a chave: mantém o valor do login (compatibilidade).
      if (meta.containsKey('permitir_reabrir_pedido')) {
        final permitirReabrir = meta['permitir_reabrir_pedido'] == true;
        if (config.permitirReabrirPedido != permitirReabrir) {
          config.permitirReabrirPedido = permitirReabrir;
          configChanged = true;
          AppLog.instance.info(
            'sync',
            'Reabrir pedido: ${permitirReabrir ? 'habilitado' : 'desabilitado'}',
          );
        }
      }
      if (modoReais != null && config.descontoReaisItemModo != modoReais) {
        config.descontoReaisItemModo = modoReais;
        configChanged = true;
        AppLog.instance.info(
          'sync',
          'Desconto R\$ do item: ${modoReais == descontoReaisModoLinha ? 'total da linha' : 'por unidade'}',
        );
      }
      if (meta.containsKey('imp_valor_liquido')) {
        final liquido = meta['imp_valor_liquido'] == true;
        if (config.impValorLiquido != liquido) {
          config.impValorLiquido = liquido;
          configChanged = true;
        }
      }
      if (meta.containsKey('imp_sem_coluna_desconto')) {
        final semColuna = meta['imp_sem_coluna_desconto'] == true;
        if (config.impSemColunaDesconto != semColuna) {
          config.impSemColunaDesconto = semColuna;
          configChanged = true;
        }
      }
      if (configChanged) {
        await config.save();
      }
    }

    final products = List<dynamic>.from(data['products'] ?? const []);
    final productMapper = (Map<String, dynamic> r) => {
          'id': r['id'],
          'codigo': r['codigo'],
          'codigo_barras': r['codigo_barras'],
          'descricao': r['descricao'],
          'unidade': r['unidade'],
          'marca': r['marca'],
          'grupo': r['grupo'],
          'preco_venda': _d(r['preco_venda']),
          'preco_venda_prazo': _d(r['preco_venda_prazo']),
          'preco_atacado': _d(r['preco_atacado']),
          'preco_especial': _d(r['preco_especial']),
          'qtd_atacado': _d(r['qtd_atacado']),
          'estoque': _d(r['estoque']),
          'estoque_reservado': _d(r['estoque_reservado']),
          'estoque_disponivel': _d(r['estoque_disponivel'] ?? r['estoque']),
          'usa_tab_preco': _b(r['usa_tab_preco']),
          'mostrar_no_app': _b(r['mostrar_no_app']),
          'promo_preco_venda': _d(r['promo_preco_venda']),
          'foto_url': r['foto_url'],
          'ativo': _b(r['ativo']),
          'updated_at': r['updated_at'],
        };
    if (fullPull) {
      await _db.replaceProducts(products, productMapper);
      AppLog.instance.info('sync', 'Produtos substituídos: ${products.length}');
    } else {
      await _db.upsertAll('products', products, productMapper);
      // Tombstones do ERP (ativo/mostrar_no_app desligados) saem do catálogo local.
      await _db.purgeProdutosForaDoCatalogo();
    }

    _checarBloqueio();
    // Pull completo: substitui clientes do servidor em transação (não deixa base pela metade).
    // Clientes locais ainda não enviados (id < 0) são preservados.
    final customers = List<dynamic>.from(data['customers'] ?? const []);
    final customerMapper = (Map<String, dynamic> r) => {
          'id': r['id'],
          'codigo': r['codigo'],
          'nome_razao': r['nome_razao'],
          'apelido_fantasia': r['apelido_fantasia'],
          'cpf_cnpj': r['cpf_cnpj'],
          'rg_ie': r['rg_ie'],
          'endereco': r['endereco'],
          'numero': r['numero'],
          'bairro': r['bairro'],
          'cidade_nome': r['cidade_nome'],
          'uf': r['uf'],
          'cep': r['cep'],
          'email': r['email'],
          'fone1': r['fone1'],
          'celular1': r['celular1'],
          'whatsapp': r['whatsapp'],
          'limite_credito': _d(r['limite_credito']),
          'dia_pgto': r['dia_pgto'],
          'forma_pagamento_id': r['forma_pagamento_id'],
          'tabela_prazo_id': r['tabela_prazo_id'],
          'tabela_prazo_dias': r['tabela_prazo_dias'],
          'price_table_id': r['price_table_id'],
          'vendedor_fv_id': r['vendedor_fv_id'],
          'vendedor_loja_id': r['vendedor_loja_id'],
          'observacoes': r['observacoes'],
          'ativo': _b(r['ativo']),
          'updated_at': r['updated_at'],
        };
    if (fullPull && customers.isNotEmpty) {
      await _db.replaceServerCustomers(customers, customerMapper);
      AppLog.instance.info('sync', 'Clientes substituídos: ${customers.length}');
    } else {
      await _db.upsertAll('customers', customers, customerMapper);
    }
    await _db.reapplyPendingCustomerEmailUpdates();
    _checarBloqueio();

    // Rotas / dias de visita: substitui a lista da carteira a cada pull.
    if (data['visita_dias'] != null) {
      await _db.deleteAll('customer_visita_dias');
      await _db.upsertAll('customer_visita_dias', data['visita_dias'] ?? [], (r) => {
            'person_id': r['person_id'],
            'dia_semana': r['dia_semana'],
            'ordem': r['ordem'] ?? 1,
          });
    }

    // Formas de pagamento liberadas para o app: substitui a lista inteira para
    // refletir formas que deixaram de estar "Disponível Mobile".
    if (data['formas_pagamento'] != null) {
      await _db.deleteAll('formas_pagamento');
      await _db.upsertAll('formas_pagamento', data['formas_pagamento'] ?? [], (r) => {
            'id': r['id'],
            'codigo': r['codigo'],
            'descricao': r['descricao'],
            'tipo': r['tipo'],
            'tipo_movimento': r['tipo_movimento'],
            'nfce': _b(r['nfce']),
            'max_parcelas': r['max_parcelas'],
            'intervalo_parcelas': r['intervalo_parcelas'],
            'modo_prazo': r['modo_prazo'],
            'tabelas_json': jsonEncode(r['tabelas_prazo'] ?? []),
          });
    }

    // Transportadoras ativas: cache local para seleção offline no pedido.
    if (data['transportadoras'] != null) {
      await _db.ensureTransportadorasTable();
      await _db.deleteAll('transportadoras');
      await _db.upsertAll('transportadoras', data['transportadoras'] ?? [], (r) => {
            'id': r['id'],
            'codigo': (r['codigo'] ?? '').toString(),
            'nome': (r['nome'] ?? r['apelido'] ?? r['proprietario'] ?? '').toString(),
            'proprietario': (r['proprietario'] ?? '').toString(),
            'apelido': (r['apelido'] ?? '').toString(),
            'ativo': _b(r['ativo'] ?? true),
            'updated_at': r['updated_at'],
          });
    }

    // Grupos de produto (filtro na seleção de itens).
    if (data['grupos'] != null) {
      await _db.deleteAll('grupos');
      await _db.upsertAll('grupos', data['grupos'] ?? [], (r) => {
            'id': r['id'],
            'nome': r['nome'],
            'ativo': _b(r['ativo']),
            'mostrar_no_app': _b(r['mostrar_no_app'] ?? true),
            'updated_at': r['updated_at'],
          });
    }

    await _db.upsertAll('price_tables', data['price_tables'] ?? [], (r) => {
          'id': r['id'], 'codigo': r['codigo'], 'descricao': r['descricao'],
          'ativo': _b(r['ativo']), 'updated_at': r['updated_at'],
        });
    await _db.upsertAll('price_table_items', data['price_table_items'] ?? [], (r) => {
          'id': r['id'],
          'product_id': r['product_id'],
          'price_table_id': r['price_table_id'],
          // Presença do item = nível habilitado; preço vem da Precificação.
          'nivel': r['nivel'],
          'valor': _d(r['valor']),
          'fator': _d(r['fator']),
          'updated_at': r['updated_at'],
        });
    await _db.upsertAll('vendedores', data['vendedores'] ?? [], (r) => {
          'id': r['id'],
          'codigo': r['codigo'],
          'nome': r['nome'],
          'ativo': _b(r['ativo']),
          'tabela_venda_id': r['tabela_venda_id'],
        });
    _checarBloqueio();
    if (fullPull) {
      await _db.deleteAll('financeiro');
    }
    await _db.upsertAll('financeiro', data['financeiro'] ?? [], (r) => {
          'id': r['id'], 'numero': r['numero'], 'documento': r['documento'],
          'cliente_id': r['cliente_id'], 'emissao': r['emissao'], 'vencimento': r['vencimento'],
          'valor': _d(r['valor']), 'saldo': _d(r['saldo']), 'forma': r['forma'],
        });
    if (fullPull) {
      await _db.deleteAll('historico_vendas');
      await _db.deleteAll('historico_orcamentos');
      await _db.deleteAll('pedidos_fv_cache');
    }
    await _db.upsertAll('historico_vendas', data['historico_vendas'] ?? [], (r) => {
          'id': r['id'], 'numero': r['numero'], 'numero_orcamento': r['numero_orcamento'],
          'data': r['data'], 'cliente_id': r['cliente_id'],
          'total': _d(r['total']), 'status': r['status'], 'tipo': r['tipo'],
        });
    await _db.upsertAll('historico_orcamentos', data['historico_orcamentos'] ?? [], (r) => {
          'id': r['id'], 'numero': r['numero'], 'data': r['data'], 'cliente_id': r['cliente_id'],
          'total': _d(r['total']), 'status': r['status'],
        });
    // Orçamentos do ERP com itens → cache local (abre / transforma em pedido).
    for (final row in (data['historico_orcamentos'] as List?) ?? const []) {
      final m = Map<String, dynamic>.from(row as Map);
      if ((m['uuid'] ?? '').toString().isEmpty) {
        final id = m['id'];
        if (id != null) m['uuid'] = 'erp-orc-$id';
      }
      m['tipo'] = 'orcamento';
      m['situacao'] = m['situacao'] ?? m['status'];
      await _db.upsertPedidoFvCache(_mapPedidoFvCacheRow(m));
    }

    _checarBloqueio();
    for (final row in (data['pedidos_fv'] as List?) ?? const []) {
      final m = Map<String, dynamic>.from(row as Map);
      await _db.upsertPedidoFvCache(_mapPedidoFvCacheRow(m));
      await _db.applyPedidoFvSync(m);
    }

    _checarBloqueio();
    if (data['_etag'] != null) {
      await _db.setMeta('pull_etag', data['_etag'] as String);
    }
  }

  Future<void> _cacheProdutoFotos() async {
    if (config.baseUrl.isEmpty || _bloqueada) return;
    try {
      final rows = await _db.query(
        "SELECT id, foto_url FROM products WHERE IFNULL(foto_url, '') != ''",
      );
      if (rows.isEmpty) return;
      await ProdutoFotoCache.instance.syncAfterPull(
        baseUrl: config.baseUrl,
        products: rows,
      );
    } catch (e) {
      AppLog.instance.warn('sync', 'Cache de fotos: $e');
    }
  }

  Future<void> _push() async {
    final pendingCustomers = await _db.pendingCustomers();
    final pendingEmailUpdates = await _db.pendingCustomerEmailUpdates();
    final pending = await _db.pendingOrders();
    final visitasPendentes = await _db.pendingVisitasSemVenda();

    if (pendingCustomers.isEmpty &&
        pendingEmailUpdates.isEmpty &&
        pending.isEmpty &&
        visitasPendentes.isEmpty) {
      return;
    }

    final customers = pendingCustomers.map((c) {
      final payload = _parseMap((c['payload_json'] as String?) ?? '');
      return <String, dynamic>{
        'uuid': c['uuid'],
        'local_id': c['local_id'],
        'device_uuid': config.deviceUuid,
        ...payload,
      };
    }).toList();

    final emailUpdates = pendingEmailUpdates
        .map((u) => <String, dynamic>{
              'uuid': u['uuid'],
              'person_id': u['person_id'],
              'email': u['valor'] ?? '',
            })
        .toList();

    if (customers.isNotEmpty) {
      AppLog.instance.info('sync', 'Enviando ${customers.length} cliente(s)...');
    }

    if (emailUpdates.isNotEmpty) {
      AppLog.instance.info('sync', 'Enviando ${emailUpdates.length} e-mail(s) de cliente...');
    }

    if (visitasPendentes.isNotEmpty) {
      AppLog.instance.info('sync', 'Enviando ${visitasPendentes.length} visita(s) sem venda...');
    }

    if (customers.isNotEmpty || emailUpdates.isNotEmpty) {
      final customerResp = await api.push(
        [],
        customers: customers,
        customerUpdates: emailUpdates,
      );
      _checarBloqueio();
      if (customers.isNotEmpty) {
        await _applyCustomerResults(customerResp, pendingCustomers);
      }
      if (emailUpdates.isNotEmpty) {
        await _applyCustomerEmailUpdateResults(customerResp);
      }
    }

    _checarBloqueio();
    final ordersAfterCustomers = await _db.pendingOrders();
    final visitasAfterCustomers = await _db.pendingVisitasSemVenda();

    if (ordersAfterCustomers.isEmpty && visitasAfterCustomers.isEmpty) return;

    final ordersProntos = <Map<String, dynamic>>[];
    for (final o in ordersAfterCustomers) {
      final clienteId = (o['cliente_id'] as num?)?.toInt();
      if (clienteId != null && clienteId < 0) {
        final serverId = await _db.serverIdForLocalCustomer(clienteId);
        final uuid = (o['uuid'] ?? '').toString();
        if (serverId == null || serverId <= 0) {
          AppLog.instance.info('sync', 'Pedido $uuid aguarda sincronização do cliente');
          continue;
        }
        if (uuid.isNotEmpty) {
          await _db.updateOrderClienteId(uuid, serverId);
        }
        o['cliente_id'] = serverId;
      }
      ordersProntos.add(o);
    }

    final ordersPayload = ordersProntos.map((o) {
      final itens = (o['itens_json'] as String?) ?? '[]';
      final extra = _parseMap((o['extra_json'] as String?) ?? '');
      final reabertura = extra['reabertura'] == true;
      return <String, dynamic>{
        'uuid': o['uuid'],
        'tipo': o['tipo'] ?? 'orcamento',
        'cliente_id': o['cliente_id'],
        'observacoes': o['observacoes'],
        'desconto_valor': o['desconto_valor'] ?? 0,
        'percentual_desconto': extra['percentual_desconto'] ?? 0,
        'forma_pagamento': extra['forma_pagamento'],
        'forma_pagamento_id': extra['forma_pagamento_id'],
        'caixa_id': extra['caixa_id'],
        'caixa_nome': extra['caixa_nome'],
        'tabela_prazo_id': extra['tabela_prazo_id'],
        'tabela_prazo_dias': extra['tabela_prazo_dias'],
        'condicao_pagamento': extra['condicao_pagamento'],
        'price_table_id': extra['price_table_id'],
        'lista_preco_nome': extra['lista_preco_nome'],
        'frete': extra['frete'] ?? 0,
        'transportadora_id': extra['transportadora_id'],
        'transportadora_nome': extra['transportadora_nome'],
        'restricao_financeira': extra['restricao_financeira'] == true,
        'credito_liberado': extra['credito_liberado'] == true,
        'credito_titulos_vencidos': extra['credito_titulos_vencidos'] == true,
        'credito_titulos_vencidos_saldo': extra['credito_titulos_vencidos_saldo'],
        'credito_boleto_atrasado': extra['credito_boleto_atrasado'] == true,
        'credito_boleto_saldo': extra['credito_boleto_saldo'],
        'credito_limite_excedido': extra['credito_limite_excedido'] == true,
        'credito_limite': extra['credito_limite'],
        'credito_total_aberto': extra['credito_total_aberto'],
        'credito_disponivel': extra['credito_disponivel'],
        'credito_total_pedido': extra['credito_total_pedido'],
        'credito_aberto_apos_pedido': extra['credito_aberto_apos_pedido'],
        'credito_disponivel_apos_pedido': extra['credito_disponivel_apos_pedido'],
        'credito_cliente_em_debito': extra['credito_cliente_em_debito'] == true,
        'credito_motivo': extra['credito_motivo'],
        'latitude': o['latitude'],
        'longitude': o['longitude'],
        'created_at': o['created_at'],
        'device_uuid': config.deviceUuid,
        'itens': _parseItens(itens),
        if (reabertura) 'reabertura': true,
      };
    }).toList();

    final visitasPayload = visitasAfterCustomers
        .map((v) => <String, dynamic>{
              'uuid': v['uuid'],
              'cliente_id': v['cliente_id'],
              'motivo': v['motivo'],
              'latitude': v['latitude'],
              'longitude': v['longitude'],
              'created_at': v['created_at'],
              'device_uuid': config.deviceUuid,
            })
        .toList();

    if (ordersPayload.isEmpty && visitasPayload.isEmpty) return;

    if (ordersPayload.isNotEmpty) {
      AppLog.instance.info('sync', 'Enviando ${ordersPayload.length} pedido(s)...');
    }

    _checarBloqueio();
    final resp = await api.push(ordersPayload, visitasSemVenda: visitasPayload);
    _checarBloqueio();
    final results = (resp['results'] as List<dynamic>? ?? []);
    var enviados = 0;
    var comErro = 0;
    var edicoesLiberadas = 0;
    for (final res in results) {
      final m = Map<String, dynamic>.from(res as Map);
      final uuid = m['uuid']?.toString();
      if (uuid == null || uuid.isEmpty) continue;
      final st = (m['status'] ?? '').toString();
      final duplicado = m['duplicado'] == true;
      final reaberturaLocal = await _outboxEhReabertura(uuid);
      final dec = decidirReaberturaPush(
        status: st,
        duplicado: duplicado,
        reaberturaLocal: reaberturaLocal,
        situacao: m['situacao']?.toString(),
        erroServidor: m['erro']?.toString(),
        codigo: m['codigo']?.toString(),
      );

      if (dec.descartarEdicao) {
        edicoesLiberadas++;
        // Bloqueio liberado no ERP (ex.: administrador): a edição salva neste aparelho não vale
        // mais. Descarta e volta a mostrar o pedido como está no ERP (o próximo pull o atualiza).
        await _db.descartarReaberturaPendente(uuid);
        await _db.setEmEdicaoFv(uuid, false);
        AppLog.instance.warn(
          'sync',
          'Edição do pedido descartada: ${m['erro'] ?? 'bloqueio liberado no ERP'}',
        );
        continue;
      }

      await _db.markOrder(
        uuid,
        dec.statusLocal,
        erro: dec.erro,
        numero: (st == 'importado' || (duplicado && !reaberturaLocal))
            ? m['numero']?.toString()
            : null,
        numeroPedido: (st == 'importado' || (duplicado && !reaberturaLocal))
            ? m['numero_pedido']?.toString()
            : null,
      );
      if (dec.liberarLockLocal) {
        await _db.setEmEdicaoFv(uuid, false);
        // Reabertura concluída: reenvios seguintes voltam a ser idempotentes (duplicado).
        await _db.limparReaberturaOutbox(uuid);
      }
      if (dec.contarEnviado) enviados++;
      if (dec.contarErro) comErro++;
    }
    if (edicoesLiberadas > 0) edicaoLiberada?.call();
    if (comErro > 0) {
      AppLog.instance.warn('sync', 'Pedidos: $enviados enviado(s), $comErro com erro');
    } else if (enviados > 0) {
      AppLog.instance.ok('sync', 'Pedidos: $enviados enviado(s)');
    }

    final visitaResults = (resp['visita_results'] as List<dynamic>? ?? []);
    var visitasOk = 0;
    var visitasErro = 0;
    for (final res in visitaResults) {
      final m = Map<String, dynamic>.from(res as Map);
      final uuid = m['uuid']?.toString();
      if (uuid == null) continue;
      if (m['status'] == 'importado') {
        await _db.markVisitaSemVenda(uuid, 'enviado');
        visitasOk++;
      } else if (m['status'] == 'erro') {
        await _db.markVisitaSemVenda(uuid, 'erro', erro: m['erro']?.toString());
        visitasErro++;
      }
    }
    if (visitasErro > 0) {
      AppLog.instance.warn('sync', 'Visitas: $visitasOk enviada(s), $visitasErro com erro');
    } else if (visitasOk > 0) {
      AppLog.instance.ok('sync', 'Visitas: $visitasOk enviada(s)');
    }
  }

  Future<void> _applyCustomerResults(
    Map<String, dynamic> resp,
    List<Map<String, dynamic>> pendingCustomers,
  ) async {
    final customerResults = (resp['customer_results'] as List<dynamic>? ?? []);
    var clientesOk = 0;
    var clientesErro = 0;

    for (final res in customerResults) {
      final m = Map<String, dynamic>.from(res as Map);
      final uuid = m['uuid']?.toString();
      if (uuid == null) continue;

      if (m['status'] == 'importado') {
        final serverId = (m['person_id'] as num?)?.toInt();
        final localId = (m['local_id'] as num?)?.toInt();
        if (serverId != null && localId != null) {
          Map<String, dynamic>? outbox;
          for (final c in pendingCustomers) {
            if (c['uuid'] == uuid) {
              outbox = c;
              break;
            }
          }
          if (outbox != null) {
            final payload = _parseMap((outbox['payload_json'] as String?) ?? '');
            final row = Map<String, dynamic>.from(payload)
              ..['codigo'] = m['codigo']?.toString() ?? payload['codigo'] ?? '';
            await _db.remapCustomerId(localId, serverId, row);
          }
        }
        await _db.markCustomer(uuid, 'enviado', serverId: serverId);
        clientesOk++;
      } else if (m['status'] == 'erro') {
        await _db.markCustomer(uuid, 'erro', erro: m['erro']?.toString());
        clientesErro++;
      }
    }

    if (clientesErro > 0) {
      AppLog.instance.warn('sync', 'Clientes: $clientesOk enviado(s), $clientesErro com erro');
    } else if (clientesOk > 0) {
      AppLog.instance.ok('sync', 'Clientes: $clientesOk enviado(s)');
    }
  }

  Future<void> _applyCustomerEmailUpdateResults(Map<String, dynamic> resp) async {
    final results = (resp['customer_update_results'] as List<dynamic>? ?? []);
    var ok = 0;
    var comErro = 0;

    for (final res in results) {
      final m = Map<String, dynamic>.from(res as Map);
      final uuid = m['uuid']?.toString();
      if (uuid == null || uuid.isEmpty) continue;

      if (m['status'] == 'importado') {
        await _db.markCustomerEmailUpdate(uuid, 'enviado');
        ok++;
      } else if (m['status'] == 'erro') {
        await _db.markCustomerEmailUpdate(uuid, 'erro', erro: m['erro']?.toString());
        comErro++;
      }
    }

    if (comErro > 0) {
      AppLog.instance.warn('sync', 'E-mails de cliente: $ok enviado(s), $comErro com erro');
    } else if (ok > 0) {
      AppLog.instance.ok('sync', 'E-mails de cliente: $ok enviado(s)');
    }
  }

  static Map<String, dynamic> mapPedidoFvCacheRow(Map<String, dynamic> row) {
    final situacao = (row['situacao'] ?? '').toString();
    var status = (row['status'] ?? '').toString();
    if (situacao == 'faturado') {
      status = 'faturado';
    } else if (situacao == 'cancelado') {
      status = 'cancelado';
    } else if (situacao == 'financeiro') {
      status = 'financeiro';
    } else if (status == 'importado') {
      status = 'enviado';
    }

    final extra = <String, dynamic>{
      // Dados do cabeçalho enviados pelo ERP (tabela de preços, frete, transportadora, prazo...).
      if (row['extra'] is Map) ...Map<String, dynamic>.from(row['extra'] as Map),
      if (row['forma_pagamento'] != null) 'forma_pagamento': row['forma_pagamento'],
      if (row['condicao_pagamento'] != null) 'condicao_pagamento': row['condicao_pagamento'],
      if (row['percentual_desconto'] != null) 'percentual_desconto': row['percentual_desconto'],
    };

    return {
      'uuid': row['uuid'],
      'cliente_id': row['cliente_id'],
      'tipo': row['tipo'] ?? 'pedido',
      'numero': row['numero'],
      'numero_pedido': row['numero_pedido'],
      'total': _d(row['total']),
      'observacoes': row['observacoes'],
      'desconto_valor': _d(row['desconto_valor']),
      'itens_json': jsonEncode(row['itens'] ?? []),
      'extra_json': jsonEncode(extra),
      'created_at': row['created_at'] ?? row['data'],
      'status': status,
      'situacao': situacao,
      'em_edicao_fv': row['em_edicao_fv'] == true || row['em_edicao_fv'] == 1,
      'em_edicao_erp': row['em_edicao_erp'] == true || row['em_edicao_erp'] == 1,
    };
  }

  Future<bool> _outboxEhReabertura(String uuid) async {
    final row = await _db.outboxOrderByUuid(uuid);
    if (row == null) return false;
    final extra = _parseMap((row['extra_json'] as String?) ?? '');
    return extra['reabertura'] == true;
  }

  // Compatível com chamadas internas antigas.
  static Map<String, dynamic> _mapPedidoFvCacheRow(Map<String, dynamic> row) =>
      mapPedidoFvCacheRow(row);

  static List<dynamic> _parseItens(String json) {
    try {
      if (json.trim().isEmpty) return [];
      final decoded = jsonDecode(json);
      return decoded is List ? decoded : [];
    } catch (_) {
      return [];
    }
  }

  static Map<String, dynamic> _parseMap(String json) {
    try {
      if (json.trim().isEmpty) return {};
      final decoded = jsonDecode(json);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : {};
    } catch (_) {
      return {};
    }
  }

  static double _d(dynamic v) => v == null ? 0.0 : (v is num ? v.toDouble() : double.tryParse(v.toString()) ?? 0.0);
  static int _b(dynamic v) => (v == true || v == 1 || v == '1') ? 1 : 0;
}
