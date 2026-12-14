import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:unitec_forca_vendas/db/local_db.dart';
import 'package:unitec_forca_vendas/sync/sync_service.dart';
import 'package:unitec_forca_vendas/ui/format.dart';

const _uuid = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';

void main() {
  late Directory tmpDir;
  late LocalDb local;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('fv_reabrir_');
    local = await LocalDb.openForTest(p.join(tmpDir.path, 't.db'));
  });

  tearDown(() async {
    await (await local.db).close();
    if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
  });

  Future<void> outbox({
    required String status,
    required bool reabertura,
    String itens = '[{"product_id":1,"quantidade":1,"preco_unitario":10}]',
  }) {
    return local.insertOutbox({
      'uuid': _uuid,
      'cliente_id': 1,
      'tipo': 'pedido',
      'total': 10,
      'itens_json': itens,
      'created_at': '2026-11-01T12:00:00Z',
      'status': status,
      'numero': '100',
      'numero_pedido': '55',
      'extra_json': jsonEncode({'frete': 1, if (reabertura) 'reabertura': true}),
    });
  }

  Future<void> cache({String itens = '[{"product_id":1,"quantidade":2,"preco_unitario":10}]'}) {
    return local.upsertPedidoFvCache({
      'uuid': _uuid,
      'cliente_id': 1,
      'tipo': 'pedido',
      'numero': '100',
      'numero_pedido': '55',
      'total': 20,
      'itens_json': itens,
      'extra_json': jsonEncode({'frete': 12.5, 'transportadora_id': 7}),
      'status': 'enviado',
      'situacao': 'pendente',
      'em_edicao_fv': true,
    });
  }

  test('reabrir parte da cópia do ERP, não da fila local antiga', () async {
    await outbox(status: 'enviado', reabertura: false);
    await cache();

    final doc = await local.orderForReabertura(_uuid);
    expect(doc, isNotNull);
    expect(jsonDecode(doc!['extra_json'] as String)['frete'], 12.5);
    expect(jsonDecode(doc['itens_json'] as String).first['quantidade'], 2);
    expect(doc['numero'], '100');
    expect(doc['numero_pedido'], '55');
  });

  test('edição salva e não enviada continua vindo da fila local', () async {
    await outbox(status: 'pendente', reabertura: true);
    await cache();

    final doc = await local.orderForReabertura(_uuid);
    expect(jsonDecode(doc!['extra_json'] as String)['frete'], 1);
    expect(await local.temReaberturaPendente(_uuid), isTrue);
  });

  test('sem itens no ERP (cópia vazia) cai para a fila local', () async {
    await outbox(status: 'enviado', reabertura: false);
    await cache(itens: '[]');

    final doc = await local.orderForReabertura(_uuid);
    expect(jsonDecode(doc!['itens_json'] as String).first['quantidade'], 1);
  });

  test('reabertura concluída deixa de ser reabertura e de estar pendente', () async {
    await outbox(status: 'financeiro', reabertura: true);
    expect(await local.temReaberturaPendente(_uuid), isTrue);

    await local.limparReaberturaOutbox(_uuid);

    final row = await local.outboxOrderByUuid(_uuid);
    expect(jsonDecode(row!['extra_json'] as String).containsKey('reabertura'), isFalse);
    expect(jsonDecode(row['extra_json'] as String)['frete'], 1);
    expect(await local.temReaberturaPendente(_uuid), isFalse);
  });

  test('pedido já enviado com a marca antiga de reabertura não conta como pendente', () async {
    await outbox(status: 'enviado', reabertura: true);
    expect(await local.temReaberturaPendente(_uuid), isFalse);
  });

  test('cancelar edição descarta a edição não enviada e volta para a cópia do ERP', () async {
    await outbox(status: 'pendente', reabertura: true);
    await cache();

    await local.setEmEdicaoFv(_uuid, false);
    await local.descartarReaberturaPendente(_uuid);

    expect(await local.outboxOrderByUuid(_uuid), isNull);
    expect(await local.isEmEdicaoFv(_uuid), isFalse);
    final doc = await local.orderForPdf(_uuid);
    expect(doc!['numero'], '100');
  });

  test('cancelar edição sem cópia do ERP só encerra a reabertura (mantém o pedido)', () async {
    await outbox(status: 'pendente', reabertura: true);

    await local.descartarReaberturaPendente(_uuid);

    final row = await local.outboxOrderByUuid(_uuid);
    expect(row, isNotNull);
    expect(row!['status'], 'enviado');
    expect(jsonDecode(row['extra_json'] as String).containsKey('reabertura'), isFalse);
  });

  test('cancelar edição sem edição pendente não apaga nada', () async {
    await outbox(status: 'enviado', reabertura: false);
    await cache();

    await local.descartarReaberturaPendente(_uuid);

    expect(await local.outboxOrderByUuid(_uuid), isNotNull);
  });

  test('pull do ERP traz tabela, frete, transportadora, prazo e dados do item', () {
    final row = SyncService.mapPedidoFvCacheRow({
      'uuid': _uuid,
      'tipo': 'pedido',
      'situacao': 'pendente',
      'status': 'importado',
      'total': 100,
      'forma_pagamento': 'Boleto',
      'condicao_pagamento': null,
      'extra': {
        'frete': 12.5,
        'transportadora_id': 7,
        'tabela_prazo_id': 3,
        'tabela_prazo_dias': '30,60',
        'price_table_id': 4,
        'forma_pagamento_id': 2,
      },
      'itens': [
        {
          'product_id': 10,
          'quantidade': 2,
          'preco_unitario': 50,
          'price_table_id': 4,
          'tabela_nivel': 'atacado',
          'preco_original': 60,
        },
      ],
    });

    final extra = jsonDecode(row['extra_json'] as String) as Map;
    expect(extra['frete'], 12.5);
    expect(extra['transportadora_id'], 7);
    expect(extra['tabela_prazo_dias'], '30,60');
    expect(extra['price_table_id'], 4);
    expect(extra['forma_pagamento_id'], 2);
    expect(extra['forma_pagamento'], 'Boleto');

    final item = (jsonDecode(row['itens_json'] as String) as List).first as Map;
    expect(item['price_table_id'], 4);
    expect(item['tabela_nivel'], 'atacado');
    expect(item['preco_original'], 60);
  });

  test('Pix já pago vindo do ERP é preservado na reabertura', () async {
    final row = SyncService.mapPedidoFvCacheRow({
      'uuid': _uuid,
      'tipo': 'pedido',
      'situacao': 'pendente',
      'status': 'importado',
      'total': 100,
      'extra': {
        'frete': 0,
        'pix_pago': true,
        'pix_cobranca_id': 77,
        'pix_valor': 100,
      },
      'itens': [
        {'product_id': 10, 'quantidade': 2, 'preco_unitario': 50},
      ],
    });
    await local.upsertPedidoFvCache(row);

    final doc = await local.orderForReabertura(_uuid);
    final extra = jsonDecode(doc!['extra_json'] as String) as Map;
    expect(extra['pix_pago'], true);
    expect(extra['pix_cobranca_id'], 77);
    expect(extra['pix_valor'], 100);
  });

  test('ERP antigo (extra vazio ou ausente) continua funcionando', () {
    final semExtra = SyncService.mapPedidoFvCacheRow({
      'uuid': _uuid,
      'forma_pagamento': 'Dinheiro',
      'itens': [],
    });
    expect(jsonDecode(semExtra['extra_json'] as String), {'forma_pagamento': 'Dinheiro'});

    final extraLista = SyncService.mapPedidoFvCacheRow({
      'uuid': _uuid,
      'extra': [],
      'itens': [],
    });
    expect(jsonDecode(extraLista['extra_json'] as String), isEmpty);
  });

  test('situações reabríveis iguais às do ERP: pendente, financeiro e confirmado', () {
    for (final s in ['pendente', 'financeiro', 'confirmado']) {
      expect(situacaoPermiteReabrir(s), isTrue, reason: s);
    }
    for (final s in ['faturado', 'cancelado', 'aguardando', 'qualquer']) {
      expect(situacaoPermiteReabrir(s, statusLocal: 'enviado'), isFalse, reason: s);
    }
    // Sem situação do ERP ainda (pedido recém-enviado): decide pelo status local.
    expect(situacaoPermiteReabrir(null, statusLocal: 'enviado'), isTrue);
    expect(situacaoPermiteReabrir('', statusLocal: 'pendente'), isFalse);
  });
}
