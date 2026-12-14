/// Decisões puras do resultado do push na reabertura (testável sem SQLite/HTTP).
class ReaberturaPushDecisao {
  const ReaberturaPushDecisao({
    required this.statusLocal,
    required this.liberarLockLocal,
    required this.contarEnviado,
    required this.contarErro,
    this.erro,
    this.descartarEdicao = false,
  });

  final String statusLocal;
  final bool liberarLockLocal;
  final bool contarEnviado;
  final bool contarErro;
  final String? erro;

  /// O ERP liberou o bloqueio (ou ele é de outro aparelho): a edição local não enviada é descartada.
  final bool descartarEdicao;
}

/// Código devolvido pelo ERP quando a edição enviada não tem mais o bloqueio (ex.: liberada pelo administrador).
const codigoEdicaoLiberada = 'fv_edicao_liberada';

/// Aviso ao vendedor quando a edição local é descartada por esse motivo.
const msgEdicaoLiberada =
    'A edição deste pedido foi liberada pelo administrador. As alterações locais não foram aplicadas.';

/// Define o que fazer com a outbox após o ACK do ERP.
ReaberturaPushDecisao decidirReaberturaPush({
  required String status,
  required bool duplicado,
  required bool reaberturaLocal,
  String? situacao,
  String? erroServidor,
  String? codigo,
}) {
  if (reaberturaLocal && codigo == codigoEdicaoLiberada) {
    return const ReaberturaPushDecisao(
      statusLocal: 'enviado',
      liberarLockLocal: true,
      contarEnviado: false,
      contarErro: false,
      descartarEdicao: true,
    );
  }

  if (duplicado && reaberturaLocal) {
    return const ReaberturaPushDecisao(
      statusLocal: 'pendente',
      liberarLockLocal: false,
      contarEnviado: false,
      contarErro: true,
      erro: 'Reabertura não aplicada no ERP. Verifique o parâmetro Permitir Reabrir Pedido.',
    );
  }

  if (status == 'importado' || duplicado) {
    final local = (situacao ?? '') == 'financeiro' ? 'financeiro' : 'enviado';
    return ReaberturaPushDecisao(
      statusLocal: local,
      // Só libera após update real (importado sem duplicado). ACK idempotente não mexe no lock.
      liberarLockLocal: status == 'importado' && ! duplicado,
      contarEnviado: true,
      contarErro: false,
    );
  }

  if (status == 'erro') {
    return ReaberturaPushDecisao(
      statusLocal: reaberturaLocal ? 'pendente' : 'erro',
      liberarLockLocal: false,
      contarEnviado: false,
      contarErro: true,
      erro: erroServidor,
    );
  }

  return ReaberturaPushDecisao(
    statusLocal: reaberturaLocal ? 'pendente' : 'erro',
    liberarLockLocal: false,
    contarEnviado: false,
    contarErro: true,
    erro: erroServidor ?? 'Resposta de sync inesperada.',
  );
}
