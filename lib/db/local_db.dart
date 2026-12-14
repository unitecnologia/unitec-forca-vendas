import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'customer_digits_migration.dart';

/// Banco local SQLite (offline-first). Catálogo é read-only (pull);
/// pedidos ficam numa fila (outbox) até subirem no push.
class LocalDb {
  LocalDb._();
  static final LocalDb instance = LocalDb._();

  Database? _db;

  Future<Database> get db async {
    _db ??= await _open();
    return _db!;
  }

  /// Abre um arquivo SQLite com o mesmo schema/migrations do app (testes).
  static Future<Database> openAtPath(String path, {int version = 24}) {
    return openDatabase(
      path,
      version: version,
      onUpgrade: _onUpgrade,
      onCreate: _onCreate,
    );
  }

  static Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      await db.execute(_createOutboxCustomersSql);
    }
    if (oldVersion < 3) {
      await db.execute('ALTER TABLE outbox_orders ADD COLUMN extra_json TEXT');
    }
    if (oldVersion < 4) {
      await db.execute(_createFormasPagamentoSql);
      await db.execute('ALTER TABLE customers ADD COLUMN forma_pagamento_id INTEGER');
      await db.execute('ALTER TABLE customers ADD COLUMN tabela_prazo_id INTEGER');
      await db.execute('ALTER TABLE customers ADD COLUMN tabela_prazo_dias TEXT');
    }
    if (oldVersion < 5) {
      await db.execute(_createHistoricoOrcamentosSql);
    }
    if (oldVersion < 6) {
      await db.execute(_createVisitasSemVendaSql);
    }
    if (oldVersion < 7) {
      await db.execute('ALTER TABLE products ADD COLUMN estoque_reservado REAL DEFAULT 0');
      await db.execute('ALTER TABLE products ADD COLUMN estoque_disponivel REAL');
      await db.execute(
        'UPDATE products SET estoque_disponivel = estoque, estoque_reservado = 0 '
        'WHERE estoque_disponivel IS NULL',
      );
    }
    if (oldVersion < 8) {
      await db.execute('ALTER TABLE customers ADD COLUMN vendedor_fv_id INTEGER');
      await db.execute('ALTER TABLE customers ADD COLUMN vendedor_loja_id INTEGER');
    }
    if (oldVersion < 9) {
      await db.execute('ALTER TABLE outbox_orders ADD COLUMN numero_pedido TEXT');
      await db.execute('ALTER TABLE historico_vendas ADD COLUMN numero_orcamento TEXT');
    }
    if (oldVersion < 10) {
      await db.execute(_createPedidosFvCacheSql);
    }
    if (oldVersion < 11) {
      await db.execute('ALTER TABLE customers ADD COLUMN rg_ie TEXT');
    }
    if (oldVersion < 12) {
      await db.execute(_createCustomerVisitaDiasSql);
    }
    if (oldVersion < 13) {
      await db.execute(_createGruposSql);
    }
    if (oldVersion < 14) {
      await db.execute('ALTER TABLE products ADD COLUMN preco_especial REAL DEFAULT 0');
      await db.execute('ALTER TABLE vendedores ADD COLUMN tabela_venda_id INTEGER');
    }
    if (oldVersion < 15) {
      await db.execute('ALTER TABLE customers ADD COLUMN price_table_id INTEGER');
    }
    if (oldVersion < 16) {
      await db.execute('DROP TABLE IF EXISTS transportadoras');
      await db.execute(_createTransportadorasSql);
      // Força pull completo na próxima sync para popular transportadoras.
      await db.delete('sync_meta', where: 'k = ?', whereArgs: ['pull_etag']);
    }
    if (oldVersion < 17) {
      await db.execute(
        'ALTER TABLE formas_pagamento ADD COLUMN tipo_movimento TEXT',
      );
    }
    if (oldVersion < 18) {
      await db.execute('ALTER TABLE customers ADD COLUMN observacoes TEXT');
    }
    if (oldVersion < 19) {
      await migrateCustomersCpfCnpjDigits(db);
    }
    if (oldVersion < 20) {
      await db.execute(_createOutboxCustomerUpdatesSql);
    }
    if (oldVersion < 21) {
      final formasInfo = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='formas_pagamento'",
      );
      if (formasInfo.isNotEmpty) {
        final cols = await db.rawQuery('PRAGMA table_info(formas_pagamento)');
        final hasIntervalo = cols.any((c) => c['name'] == 'intervalo_parcelas');
        if (!hasIntervalo) {
          await db.execute(
            'ALTER TABLE formas_pagamento ADD COLUMN intervalo_parcelas INTEGER',
          );
        }
      }
      // Força pull completo para popular intervalo_parcelas nas formas cacheadas.
      await db.delete('sync_meta', where: 'k = ?', whereArgs: ['pull_etag']);
    }
    if (oldVersion < 22) {
      final formasInfo = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='formas_pagamento'",
      );
      if (formasInfo.isNotEmpty) {
        final cols = await db.rawQuery('PRAGMA table_info(formas_pagamento)');
        final hasModo = cols.any((c) => c['name'] == 'modo_prazo');
        if (!hasModo) {
          await db.execute(
            'ALTER TABLE formas_pagamento ADD COLUMN modo_prazo TEXT',
          );
        }
      }
      // Força pull completo para popular modo_prazo nas formas cacheadas.
      await db.delete('sync_meta', where: 'k = ?', whereArgs: ['pull_etag']);
    }
    if (oldVersion < 23) {
      final cols = await db.rawQuery('PRAGMA table_info(price_table_items)');
      final hasNivel = cols.any((c) => c['name'] == 'nivel');
      if (!hasNivel) {
        await db.execute('ALTER TABLE price_table_items ADD COLUMN nivel TEXT');
      }
      // Pull completo: price_table_items agora traz nivel (habilitação Tab. Preço).
      await db.delete('sync_meta', where: 'k = ?', whereArgs: ['pull_etag']);
    }
    if (oldVersion < 24) {
      final cols = await db.rawQuery('PRAGMA table_info(pedidos_fv_cache)');
      final names = cols.map((c) => c['name']).toSet();
      if (!names.contains('em_edicao_fv')) {
        await db.execute(
          'ALTER TABLE pedidos_fv_cache ADD COLUMN em_edicao_fv INTEGER DEFAULT 0',
        );
      }
      if (!names.contains('em_edicao_erp')) {
        await db.execute(
          'ALTER TABLE pedidos_fv_cache ADD COLUMN em_edicao_erp INTEGER DEFAULT 0',
        );
      }
    }
  }

  /// Instância isolada (testes). Não usa o banco do aparelho.
  static Future<LocalDb> openForTest(String path) async {
    final local = LocalDb._();
    local._db = await openAtPath(path);
    return local;
  }

  static Future<void> _onCreate(Database db, int version) async {
        await db.execute('''
          CREATE TABLE products (
            id INTEGER PRIMARY KEY,
            codigo TEXT, codigo_barras TEXT, descricao TEXT, unidade TEXT,
            marca TEXT, grupo TEXT,
            preco_venda REAL, preco_venda_prazo REAL, preco_atacado REAL, preco_especial REAL,
            qtd_atacado REAL,
            estoque REAL, estoque_reservado REAL, estoque_disponivel REAL,
            usa_tab_preco INTEGER, mostrar_no_app INTEGER,
            promo_preco_venda REAL, foto_url TEXT, ativo INTEGER, updated_at TEXT
          )''');
        await db.execute('''
          CREATE TABLE customers (
            id INTEGER PRIMARY KEY,
            codigo TEXT, nome_razao TEXT, apelido_fantasia TEXT, cpf_cnpj TEXT, cpf_cnpj_digits TEXT, rg_ie TEXT,
            endereco TEXT, numero TEXT, bairro TEXT, cidade_nome TEXT, uf TEXT, cep TEXT,
            email TEXT, fone1 TEXT, celular1 TEXT, whatsapp TEXT,
            limite_credito REAL, dia_pgto INTEGER,
            forma_pagamento_id INTEGER, tabela_prazo_id INTEGER, tabela_prazo_dias TEXT,
            price_table_id INTEGER,
            vendedor_fv_id INTEGER, vendedor_loja_id INTEGER,
            observacoes TEXT,
            ativo INTEGER, updated_at TEXT
          )''');
        await createCustomersCpfCnpjDigitsUniqueIndex(db);
        await db.execute('''
          CREATE TABLE price_tables (
            id INTEGER PRIMARY KEY, codigo TEXT, descricao TEXT, ativo INTEGER, updated_at TEXT
          )''');
        await db.execute('''
          CREATE TABLE price_table_items (
            id INTEGER PRIMARY KEY, product_id INTEGER, price_table_id INTEGER,
            nivel TEXT, valor REAL, fator REAL, updated_at TEXT
          )''');
        await db.execute('''
          CREATE TABLE vendedores (
            id INTEGER PRIMARY KEY, codigo TEXT, nome TEXT, ativo INTEGER, tabela_venda_id INTEGER
          )''');
        await db.execute('''
          CREATE TABLE financeiro (
            id INTEGER PRIMARY KEY, numero TEXT, documento TEXT, cliente_id INTEGER,
            emissao TEXT, vencimento TEXT, valor REAL, saldo REAL, forma TEXT
          )''');
        await db.execute('''
          CREATE TABLE historico_vendas (
            id INTEGER PRIMARY KEY, numero TEXT, numero_orcamento TEXT, data TEXT, cliente_id INTEGER,
            total REAL, status TEXT, tipo TEXT
          )''');
        await db.execute(_createHistoricoOrcamentosSql);
        await db.execute(_createCustomerVisitaDiasSql);
        await db.execute(_createGruposSql);
        await db.execute('''
          CREATE TABLE outbox_orders (
            uuid TEXT PRIMARY KEY,
            cliente_id INTEGER, tipo TEXT, observacoes TEXT,
            desconto_valor REAL, total REAL,
            latitude REAL, longitude REAL,
            itens_json TEXT,
            created_at TEXT,
            status TEXT,        -- pendente | enviado | erro | rascunho
            erro TEXT,
            numero TEXT,
            numero_pedido TEXT,
            extra_json TEXT     -- campos comerciais (forma, condicao, frete, lista, pct)
          )''');
        await db.execute('''
          CREATE TABLE sync_meta ( k TEXT PRIMARY KEY, v TEXT )''');
        await db.execute(_createOutboxCustomersSql);
        await db.execute(_createOutboxCustomerUpdatesSql);
        await db.execute(_createFormasPagamentoSql);
        await db.execute(_createTransportadorasSql);
        await db.execute(_createVisitasSemVendaSql);
        await db.execute(_createPedidosFvCacheSql);
  }

  static Future<String> _path() async => p.join(await getDatabasesPath(), 'unitec_fv.db');

  Future<Database> _open() async => openAtPath(await _path());

  /// Reset da base: fecha e apaga o arquivo SQLite inteiro (catálogo, clientes,
  /// pedidos, outbox, históricos). O próximo acesso cria uma base vazia.
  Future<void> apagarBase() async {
    final path = await _path();
    final atual = _db;
    _db = null;
    if (atual != null && atual.isOpen) {
      await atual.close();
    }
    await deleteDatabase(path);
    if (await databaseExists(path)) {
      throw StateError('Não foi possível apagar a base local.');
    }
  }

  static const String _createPedidosFvCacheSql = '''
          CREATE TABLE IF NOT EXISTS pedidos_fv_cache (
            uuid TEXT PRIMARY KEY,
            cliente_id INTEGER,
            tipo TEXT,
            numero TEXT,
            numero_pedido TEXT,
            total REAL,
            observacoes TEXT,
            desconto_valor REAL,
            itens_json TEXT,
            extra_json TEXT,
            created_at TEXT,
            status TEXT,
            situacao TEXT,
            em_edicao_fv INTEGER DEFAULT 0,
            em_edicao_erp INTEGER DEFAULT 0
          )''';

  static const String _createVisitasSemVendaSql = '''
          CREATE TABLE IF NOT EXISTS visitas_sem_venda (
            uuid TEXT PRIMARY KEY,
            cliente_id INTEGER,
            motivo TEXT,
            latitude REAL,
            longitude REAL,
            created_at TEXT,
            status TEXT,
            erro TEXT
          )''';

  static const String _createHistoricoOrcamentosSql = '''
          CREATE TABLE IF NOT EXISTS historico_orcamentos (
            id INTEGER PRIMARY KEY, numero TEXT, data TEXT, cliente_id INTEGER,
            total REAL, status TEXT
          )''';

  static const String _createFormasPagamentoSql = '''
          CREATE TABLE IF NOT EXISTS formas_pagamento (
            id INTEGER PRIMARY KEY,
            codigo INTEGER, descricao TEXT, tipo TEXT,
            tipo_movimento TEXT,
            nfce INTEGER, max_parcelas INTEGER,
            intervalo_parcelas INTEGER,
            modo_prazo TEXT,
            tabelas_json TEXT   -- [{id, dias, ordem}, ...]
          )''';

  static const String _createTransportadorasSql = '''
          CREATE TABLE IF NOT EXISTS transportadoras (
            id INTEGER PRIMARY KEY,
            codigo TEXT,
            nome TEXT,
            proprietario TEXT,
            apelido TEXT,
            ativo INTEGER DEFAULT 1,
            updated_at TEXT
          )''';

  static const String _createOutboxCustomersSql = '''
          CREATE TABLE IF NOT EXISTS outbox_customers (
            uuid TEXT PRIMARY KEY,
            local_id INTEGER,
            payload_json TEXT,
            created_at TEXT,
            status TEXT,        -- pendente | enviado | erro
            erro TEXT,
            server_id INTEGER
          )''';

  /// Alteração parcial de cliente já existente no ERP (hoje: só e-mail).
  static const String _createOutboxCustomerUpdatesSql = '''
          CREATE TABLE IF NOT EXISTS outbox_customer_updates (
            uuid TEXT PRIMARY KEY,
            person_id INTEGER NOT NULL,
            campo TEXT NOT NULL,
            valor TEXT,
            created_at TEXT,
            status TEXT,
            erro TEXT
          )''';

  static const String _createCustomerVisitaDiasSql = '''
          CREATE TABLE IF NOT EXISTS customer_visita_dias (
            person_id INTEGER NOT NULL,
            dia_semana INTEGER NOT NULL,
            ordem INTEGER NOT NULL DEFAULT 1,
            PRIMARY KEY (person_id, dia_semana)
          )''';

  static const String _createGruposSql = '''
          CREATE TABLE IF NOT EXISTS grupos (
            id INTEGER PRIMARY KEY,
            nome TEXT,
            ativo INTEGER DEFAULT 1,
            mostrar_no_app INTEGER DEFAULT 1,
            updated_at TEXT
          )''';

  // ---- Catálogo (pull, upsert) -------------------------------------------

  Future<void> upsertAll(String table, List<dynamic> rows, Map<String, dynamic> Function(Map<String, dynamic>) map) async {
    if (rows.isEmpty) return;
    final database = await db;
    final batch = database.batch();
    for (final r in rows) {
      var mapped = map(Map<String, dynamic>.from(r as Map));
      if (table == 'customers') {
        mapped = prepareCustomerRow(mapped);
      }
      batch.insert(table, mapped, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<List<Map<String, dynamic>>> query(String sql, [List<Object?>? args]) async {
    final database = await db;
    return database.rawQuery(sql, args);
  }

  Future<void> deleteAll(String table) async {
    final database = await db;
    await database.delete(table);
  }

  /// Remove clientes vindos do servidor (id > 0), preservando pendentes locais (id < 0).
  Future<void> deleteServerCustomers() async {
    final database = await db;
    await database.delete('customers', where: 'id > 0');
  }

  /// Substitui clientes do servidor de forma atômica (não zera a base se falhar no meio).
  Future<void> replaceServerCustomers(
    List<dynamic> rows,
    Map<String, dynamic> Function(Map<String, dynamic>) map,
  ) async {
    final database = await db;
    await database.transaction((txn) async {
      await txn.delete('customers', where: 'id > 0');
      for (final r in rows) {
        await txn.insert(
          'customers',
          prepareCustomerRow(map(Map<String, dynamic>.from(r as Map))),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

  /// Substitui o catálogo de produtos (remove inativos/excluídos do ERP).
  Future<void> replaceProducts(
    List<dynamic> rows,
    Map<String, dynamic> Function(Map<String, dynamic>) map,
  ) async {
    final database = await db;
    await database.transaction((txn) async {
      await txn.delete('products');
      for (final r in rows) {
        await txn.insert(
          'products',
          map(Map<String, dynamic>.from(r as Map)),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

  /// Remove do SQLite local produtos inativos ou com "Mostrar no App" desligado.
  /// Pedidos/histórico locais não são afetados.
  Future<void> purgeProdutosForaDoCatalogo() async {
    final database = await db;
    await database.delete(
      'products',
      where: 'ativo = 0 OR IFNULL(mostrar_no_app, 1) = 0',
    );
  }

  /// Garante a tabela local de transportadoras (pedido pode abrir antes do sync).
  Future<void> ensureTransportadorasTable() async {
    final database = await db;
    await database.execute(_createTransportadorasSql);
  }

  Future<int> count(String table) async {
    final database = await db;
    final r = await database.rawQuery('SELECT COUNT(*) c FROM $table');
    return (r.first['c'] as int?) ?? 0;
  }

  // ---- Meta ---------------------------------------------------------------

  Future<String?> getMeta(String k) async {
    final database = await db;
    final r = await database.query('sync_meta', where: 'k = ?', whereArgs: [k]);
    return r.isEmpty ? null : r.first['v'] as String?;
  }

  Future<void> setMeta(String k, String v) async {
    final database = await db;
    await database.insert('sync_meta', {'k': k, 'v': v},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> clearMeta(String k) async {
    final database = await db;
    await database.delete('sync_meta', where: 'k = ?', whereArgs: [k]);
  }

  // ---- Outbox -------------------------------------------------------------

  Future<void> insertOutbox(Map<String, dynamic> order) async {
    final database = await db;
    await database.insert('outbox_orders', order,
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Map<String, dynamic>>> pendingOrders() async {
    final database = await db;
    return database.query(
      'outbox_orders',
      where: "status IN (?, ?)",
      whereArgs: ['pendente', 'financeiro'],
      orderBy: 'created_at',
    );
  }

  /// Id do ERP já confirmado para um cliente criado no app (id local negativo).
  Future<int?> serverIdForLocalCustomer(int localId) async {
    final database = await db;
    final rows = await database.query(
      'outbox_customers',
      columns: ['server_id'],
      where: 'local_id = ? AND server_id > 0',
      whereArgs: [localId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return (rows.first['server_id'] as num?)?.toInt();
  }

  /// Troca só a referência do cliente. UUID e status do pedido permanecem.
  Future<void> updateOrderClienteId(String uuid, int clienteId) async {
    final database = await db;
    await database.update(
      'outbox_orders',
      {'cliente_id': clienteId},
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  Future<void> markOrder(String uuid, String status, {String? erro, String? numero, String? numeroPedido}) async {
    final database = await db;
    final data = <String, dynamic>{'status': status, 'erro': erro};
    if (numero != null) data['numero'] = numero;
    if (numeroPedido != null) data['numero_pedido'] = numeroPedido;
    await database.update(
      'outbox_orders',
      data,
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  /// Atualiza números/situação de pedidos já enviados (pull `pedidos_fv`).
  /// Se o ERP já reconhece o UUID, tira o pedido da fila pendente.
  Future<void> applyPedidoFvSync(Map<String, dynamic> row) async {
    final uuid = (row['uuid'] ?? '').toString();
    if (uuid.isEmpty) return;

    final database = await db;
    final existing = await database.query(
      'outbox_orders',
      columns: ['status'],
      where: 'uuid = ?',
      whereArgs: [uuid],
      limit: 1,
    );
    if (existing.isEmpty) return;

    final data = <String, dynamic>{};
    final numero = row['numero'];
    if (numero != null && numero.toString().isNotEmpty) {
      data['numero'] = numero.toString();
    }
    final numeroPedido = row['numero_pedido'];
    if (numeroPedido != null && numeroPedido.toString().isNotEmpty) {
      data['numero_pedido'] = numeroPedido.toString();
    }

    final situacao = (row['situacao'] ?? '').toString();
    final localStatus = (existing.first['status'] ?? '').toString();
    if (situacao == 'faturado') {
      data['status'] = 'faturado';
    } else if (situacao == 'cancelado') {
      data['status'] = 'cancelado';
    } else if (situacao == 'financeiro') {
      data['status'] = 'financeiro';
      data['erro'] = null;
    } else if (localStatus == 'pendente' ||
        localStatus == 'erro' ||
        localStatus == 'financeiro') {
      // ERP já tem o pedido — não deve continuar contando como pendente no app.
      // Liberação financeira (financeiro → pendente) vira "enviado".
      data['status'] = 'enviado';
      data['erro'] = null;
    }

    if (data.isEmpty) return;

    await database.update(
      'outbox_orders',
      data,
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  Future<Map<String, dynamic>?> outboxOrderByUuid(String uuid) async {
    final database = await db;
    final rows = await database.rawQuery(
      'SELECT o.*, c.nome_razao, c.apelido_fantasia, c.cpf_cnpj, c.rg_ie, c.endereco, c.numero AS cliente_numero, '
      'c.bairro, c.cidade_nome, c.uf, c.cep, c.email, c.fone1, c.celular1, c.whatsapp, '
      'c.observacoes AS cliente_observacoes '
      'FROM outbox_orders o '
      'LEFT JOIN customers c ON c.id = o.cliente_id '
      'WHERE o.uuid = ? LIMIT 1',
      [uuid],
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// Pedido completo para PDF: outbox local ou cache vindo do ERP (após reinstalar).
  Future<Map<String, dynamic>?> orderForPdf(String uuid) async {
    final outbox = await outboxOrderByUuid(uuid);
    if (outbox != null) {
      return outbox;
    }

    return _pedidoFvCacheDoc(uuid);
  }

  Future<Map<String, dynamic>?> _pedidoFvCacheDoc(String uuid) async {
    final database = await db;
    final rows = await database.rawQuery(
      'SELECT p.*, c.nome_razao, c.apelido_fantasia, c.cpf_cnpj, c.rg_ie, c.endereco, c.numero AS cliente_numero, '
      'c.bairro, c.cidade_nome, c.uf, c.cep, c.email, c.fone1, c.celular1, c.whatsapp, '
      'c.observacoes AS cliente_observacoes '
      'FROM pedidos_fv_cache p '
      'LEFT JOIN customers c ON c.id = p.cliente_id '
      'WHERE p.uuid = ? LIMIT 1',
      [uuid],
    );

    return rows.isEmpty ? null : rows.first;
  }

  static bool _extraTemReabertura(Object? extraJson) {
    try {
      final decoded = jsonDecode((extraJson ?? '').toString());
      return decoded is Map && decoded['reabertura'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Reabertura salva neste aparelho e ainda não confirmada pelo ERP (aguardando envio).
  static bool _reaberturaPendente(Map<String, dynamic>? outbox) {
    if (outbox == null) return false;
    final st = (outbox['status'] ?? '').toString();
    return (st == 'pendente' || st == 'financeiro' || st == 'erro') &&
        _extraTemReabertura(outbox['extra_json']);
  }

  Future<bool> temReaberturaPendente(String uuid) async {
    final database = await db;
    final rows = await database.query(
      'outbox_orders',
      columns: ['status', 'extra_json'],
      where: 'uuid = ?',
      whereArgs: [uuid],
      limit: 1,
    );
    return rows.isNotEmpty && _reaberturaPendente(rows.first);
  }

  /// Documento para reabrir: a cópia do ERP (lock/pull) tem os dados atuais e completos;
  /// a fila local só vale se a edição ainda não foi enviada (ou se o ERP não trouxe itens).
  Future<Map<String, dynamic>?> orderForReabertura(String uuid) async {
    final outbox = await outboxOrderByUuid(uuid);
    if (_reaberturaPendente(outbox)) {
      return outbox;
    }

    final cache = await _pedidoFvCacheDoc(uuid);
    final itens = (cache?['itens_json'] ?? '').toString().trim();
    if (cache != null && itens.isNotEmpty && itens != '[]') {
      return cache;
    }

    return outbox ?? cache;
  }

  /// Encerrou a reabertura no ERP: o próximo envio não deve mais ir como reabertura.
  Future<void> limparReaberturaOutbox(String uuid) async {
    final database = await db;
    final rows = await database.query(
      'outbox_orders',
      columns: ['extra_json'],
      where: 'uuid = ?',
      whereArgs: [uuid],
      limit: 1,
    );
    if (rows.isEmpty || !_extraTemReabertura(rows.first['extra_json'])) return;

    final extra = Map<String, dynamic>.from(
      jsonDecode(rows.first['extra_json'].toString()) as Map,
    )..remove('reabertura');
    await database.update(
      'outbox_orders',
      {'extra_json': jsonEncode(extra)},
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  /// "Cancelar edição": descarta a edição salva e não enviada deste aparelho; o pedido
  /// volta a ser exibido pela cópia do ERP. Sem cópia completa do ERP, só encerra a
  /// reabertura e mantém o pedido como enviado.
  Future<void> descartarReaberturaPendente(String uuid) async {
    if (!await temReaberturaPendente(uuid)) return;

    final cache = await _pedidoFvCacheDoc(uuid);
    final itens = (cache?['itens_json'] ?? '').toString().trim();
    final database = await db;
    if (cache != null && itens.isNotEmpty && itens != '[]') {
      await database.delete('outbox_orders', where: 'uuid = ?', whereArgs: [uuid]);
      return;
    }

    await limparReaberturaOutbox(uuid);
    await markOrder(uuid, 'enviado');
  }

  Future<void> upsertPedidoFvCache(Map<String, dynamic> row) async {
    final uuid = (row['uuid'] ?? '').toString();
    if (uuid.isEmpty) return;

    final database = await db;
    await database.insert(
      'pedidos_fv_cache',
      {
        'uuid': uuid,
        'cliente_id': row['cliente_id'],
        'tipo': row['tipo'] ?? 'pedido',
        'numero': row['numero']?.toString(),
        'numero_pedido': row['numero_pedido']?.toString(),
        'total': row['total'] ?? 0,
        'observacoes': row['observacoes']?.toString(),
        'desconto_valor': row['desconto_valor'] ?? 0,
        'itens_json': row['itens_json'] ?? '[]',
        'extra_json': row['extra_json'] ?? '{}',
        'created_at': row['created_at']?.toString() ?? row['data']?.toString(),
        'status': row['status']?.toString(),
        'situacao': row['situacao']?.toString(),
        'em_edicao_fv': row['em_edicao_fv'] == true || row['em_edicao_fv'] == 1 ? 1 : 0,
        'em_edicao_erp': row['em_edicao_erp'] == true || row['em_edicao_erp'] == 1 ? 1 : 0,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<bool> isEmEdicaoFv(String uuid) async {
    final database = await db;
    final rows = await database.query(
      'pedidos_fv_cache',
      columns: ['em_edicao_fv'],
      where: 'uuid = ?',
      whereArgs: [uuid],
      limit: 1,
    );
    if (rows.isEmpty) return false;
    final v = rows.first['em_edicao_fv'];
    return v == 1 || v == true;
  }

  Future<bool> isEmEdicaoErp(String uuid) async {
    final database = await db;
    final rows = await database.query(
      'pedidos_fv_cache',
      columns: ['em_edicao_erp'],
      where: 'uuid = ?',
      whereArgs: [uuid],
      limit: 1,
    );
    if (rows.isEmpty) return false;
    final v = rows.first['em_edicao_erp'];
    return v == 1 || v == true;
  }

  Future<void> setEmEdicaoFv(String uuid, bool value) async {
    final database = await db;
    final n = await database.update(
      'pedidos_fv_cache',
      {'em_edicao_fv': value ? 1 : 0},
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
    if (n == 0 && value) {
      await database.insert(
        'pedidos_fv_cache',
        {
          'uuid': uuid,
          'tipo': 'pedido',
          'em_edicao_fv': 1,
          'em_edicao_erp': 0,
          'itens_json': '[]',
          'extra_json': '{}',
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
  }

  Future<void> setEmEdicaoErp(String uuid, bool value) async {
    final database = await db;
    await database.update(
      'pedidos_fv_cache',
      {'em_edicao_erp': value ? 1 : 0},
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  Future<int> pendingCount() async {
    final database = await db;
    final orders = await database
        .rawQuery("SELECT COUNT(*) c FROM outbox_orders WHERE status IN ('pendente', 'financeiro')");
    final customers = await database
        .rawQuery("SELECT COUNT(*) c FROM outbox_customers WHERE status = 'pendente'");
    final updates = await database
        .rawQuery("SELECT COUNT(*) c FROM outbox_customer_updates WHERE status = 'pendente'");
    return ((orders.first['c'] as int?) ?? 0) +
        ((customers.first['c'] as int?) ?? 0) +
        ((updates.first['c'] as int?) ?? 0);
  }

  // ---- Clientes (cadastro local + fila p/ ERP) ---------------------------

  /// Gera um id local negativo (não colide com ids do ERP, que são positivos).
  int newLocalId() => -DateTime.now().millisecondsSinceEpoch;

  /// Insere/atualiza um cliente na base local (visível na lista e nos pedidos).
  Future<void> upsertCustomer(Map<String, dynamic> row) async {
    final database = await db;
    await database.insert('customers', prepareCustomerRow(row),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Lookup indexado por dígitos (unicidade offline). Vazio → null.
  Future<Map<String, dynamic>?> findCustomerByDigits(String digits) async {
    if (digits.isEmpty) return null;
    final database = await db;
    final rows = await database.query(
      'customers',
      where: 'cpf_cnpj_digits = ?',
      whereArgs: [digits],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// Substitui os dias de visita locais do cliente (1=Seg … 7=Dom).
  Future<void> replaceCustomerVisitaDias(int personId, List<int> dias) async {
    final database = await db;
    await database.transaction((txn) async {
      await txn.delete('customer_visita_dias',
          where: 'person_id = ?', whereArgs: [personId]);
      var ordem = 1;
      for (final dia in dias) {
        if (dia < 1 || dia > 7) continue;
        await txn.insert(
          'customer_visita_dias',
          {'person_id': personId, 'dia_semana': dia, 'ordem': ordem++},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

  /// Grava o e-mail na ficha local e enfileira a sincronização.
  ///
  /// Cliente ainda não enviado (id < 0): o e-mail entra no payload do cadastro
  /// pendente (`outbox_customers`), que o ERP já importa no campo `email`.
  /// Cliente do ERP (id > 0): fila `outbox_customer_updates` com só esse campo.
  Future<void> saveCustomerEmail(int id, String email) async {
    final valor = email.trim();
    final database = await db;
    await database.transaction((txn) async {
      await txn.update(
        'customers',
        {
          'email': valor,
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [id],
      );

      if (id < 0) {
        final rows = await txn.query(
          'outbox_customers',
          where: 'local_id = ? AND status = ?',
          whereArgs: [id, 'pendente'],
        );
        for (final row in rows) {
          final decoded = jsonDecode((row['payload_json'] as String?) ?? '{}');
          if (decoded is! Map) continue;
          final payload = Map<String, dynamic>.from(decoded);
          payload['email'] = valor;
          await txn.update(
            'outbox_customers',
            {'payload_json': jsonEncode(payload)},
            where: 'uuid = ?',
            whereArgs: [row['uuid']],
          );
        }
        return;
      }

      await txn.delete(
        'outbox_customer_updates',
        where: "person_id = ? AND campo = 'email' AND status = 'pendente'",
        whereArgs: [id],
      );
      await txn.insert('outbox_customer_updates', {
        'uuid': const Uuid().v4(),
        'person_id': id,
        'campo': 'email',
        'valor': valor,
        'created_at': DateTime.now().toIso8601String(),
        'status': 'pendente',
        'erro': null,
      });
    });
  }

  Future<List<Map<String, dynamic>>> pendingCustomerEmailUpdates() async {
    final database = await db;
    return database.query(
      'outbox_customer_updates',
      where: "status = ? AND campo = ?",
      whereArgs: ['pendente', 'email'],
      orderBy: 'created_at',
    );
  }

  Future<void> markCustomerEmailUpdate(String uuid, String status, {String? erro}) async {
    final database = await db;
    await database.update(
      'outbox_customer_updates',
      {'status': status, 'erro': erro},
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  /// Depois do pull, a ficha local volta a mostrar o e-mail ainda não confirmado.
  Future<void> reapplyPendingCustomerEmailUpdates() async {
    final database = await db;
    final rows = await pendingCustomerEmailUpdates();
    for (final row in rows) {
      await database.update(
        'customers',
        {'email': row['valor'] ?? ''},
        where: 'id = ?',
        whereArgs: [row['person_id']],
      );
    }
  }

  /// Atualiza telefones do cliente na base local.
  Future<void> updateCustomerPhones(
    int id, {
    required String celular1,
    required String fone1,
    required String whatsapp,
  }) async {
    final database = await db;
    await database.update(
      'customers',
      {
        'celular1': celular1,
        'fone1': fone1,
        'whatsapp': whatsapp,
        'updated_at': DateTime.now().toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Enfileira um cliente novo para envio ao ERP na próxima sincronização.
  Future<void> insertOutboxCustomer(Map<String, dynamic> row) async {
    final database = await db;
    await database.insert('outbox_customers', row,
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Map<String, dynamic>>> pendingCustomers() async {
    final database = await db;
    return database.query('outbox_customers',
        where: 'status = ?', whereArgs: ['pendente'], orderBy: 'created_at');
  }

  Future<void> markCustomer(String uuid, String status, {String? erro, int? serverId}) async {
    final database = await db;
    await database.update(
      'outbox_customers',
      {'status': status, 'erro': erro, 'server_id': serverId},
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  /// Substitui o id local negativo pelo id real do ERP e atualiza pedidos/visitas pendentes.
  Future<void> remapCustomerId(int localId, int serverId, Map<String, dynamic> row) async {
    final database = await db;
    await database.transaction((txn) async {
      await txn.delete('customers', where: 'id = ?', whereArgs: [localId]);
      final mapped = prepareCustomerRow(
        Map<String, dynamic>.from(row)..remove('visita_dias'),
      );
      mapped['id'] = serverId;
      await txn.insert('customers', mapped, conflictAlgorithm: ConflictAlgorithm.replace);

      await txn.update(
        'outbox_orders',
        {'cliente_id': serverId, 'status': 'pendente', 'erro': null},
        where: 'cliente_id = ?',
        whereArgs: [localId],
      );
      await txn.update(
        'visitas_sem_venda',
        {'cliente_id': serverId, 'status': 'pendente', 'erro': null},
        where: 'cliente_id = ?',
        whereArgs: [localId],
      );

      // Mesma regra da migration: não violar PK (person_id, dia_semana).
      final keeperDays = await txn.query(
        'customer_visita_dias',
        columns: ['dia_semana'],
        where: 'person_id = ?',
        whereArgs: [serverId],
      );
      final keepSet = keeperDays.map((r) => r['dia_semana'] as int).toSet();
      final loserDays = await txn.query(
        'customer_visita_dias',
        columns: ['dia_semana'],
        where: 'person_id = ?',
        whereArgs: [localId],
      );
      for (final dayRow in loserDays) {
        final dia = dayRow['dia_semana'] as int;
        if (keepSet.contains(dia)) {
          await txn.delete(
            'customer_visita_dias',
            where: 'person_id = ? AND dia_semana = ?',
            whereArgs: [localId, dia],
          );
        }
      }
      await txn.update(
        'customer_visita_dias',
        {'person_id': serverId},
        where: 'person_id = ?',
        whereArgs: [localId],
      );
    });
  }

  // ---- Visitas sem venda -------------------------------------------------

  Future<void> insertVisitaSemVenda(Map<String, dynamic> row) async {
    final database = await db;
    await database.insert('visitas_sem_venda', row,
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Map<String, dynamic>>> pendingVisitasSemVenda() async {
    final database = await db;
    return database.query('visitas_sem_venda',
        where: 'status = ?', whereArgs: ['pendente'], orderBy: 'created_at');
  }

  Future<void> markVisitaSemVenda(String uuid, String status, {String? erro}) async {
    final database = await db;
    await database.update(
      'visitas_sem_venda',
      {'status': status, 'erro': erro},
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  /// Clientes já atendidos na data local (pedido ou visita sem venda).
  /// Valor: `venda` | `visita`. Pedido tem prioridade sobre visita.
  Future<Map<int, String>> clientesAtendidosNoDia(DateTime diaLocal) async {
    final inicio = DateTime(diaLocal.year, diaLocal.month, diaLocal.day);
    final fim = inicio.add(const Duration(days: 1));
    final de = inicio.toUtc().toIso8601String();
    final ate = fim.toUtc().toIso8601String();

    final database = await db;
    final out = <int, String>{};

    void marcar(dynamic id, String tipo) {
      final cid = id is int ? id : int.tryParse('$id');
      if (cid == null) return;
      if (tipo == 'venda' || !out.containsKey(cid)) {
        out[cid] = tipo;
      }
    }

    final pedidos = await database.rawQuery(
      '''
      SELECT cliente_id FROM outbox_orders
      WHERE tipo = 'pedido'
        AND IFNULL(status, '') NOT IN ('rascunho', 'cancelado')
        AND cliente_id IS NOT NULL
        AND created_at >= ? AND created_at < ?
      UNION
      SELECT cliente_id FROM pedidos_fv_cache
      WHERE tipo = 'pedido'
        AND IFNULL(situacao, '') != 'cancelado'
        AND IFNULL(status, '') NOT IN ('rascunho', 'cancelado')
        AND cliente_id IS NOT NULL
        AND created_at >= ? AND created_at < ?
      ''',
      [de, ate, de, ate],
    );
    for (final r in pedidos) {
      marcar(r['cliente_id'], 'venda');
    }

    final visitas = await database.rawQuery(
      '''
      SELECT cliente_id FROM visitas_sem_venda
      WHERE cliente_id IS NOT NULL
        AND created_at >= ? AND created_at < ?
      ''',
      [de, ate],
    );
    for (final r in visitas) {
      marcar(r['cliente_id'], 'visita');
    }

    return out;
  }
}
