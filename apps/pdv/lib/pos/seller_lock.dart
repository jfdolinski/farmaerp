import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../ui/caps.dart';
import '../ui/pdv_motion.dart';
import '../ui/pdv_theme.dart';
import 'money.dart';
import 'pos_controller.dart';
import 'quote_panels.dart';

/// Tela de espera depois de concluir a venda ou o orçamento: escurece de leve a tela da venda (10%),
/// mostra num cartão o que foi concluído (e o troco, bem grande) e só libera o caixa quando o vendedor
/// do próximo atendimento se identifica. Com ela aberta, só funcionam sangria, suprimento e fechar
/// caixa (F6, F7 e F8).
class SellerLockScreen extends StatelessWidget {
  const SellerLockScreen({super.key, required this.controller, required this.sellerFocus, required this.onIdentified});

  final PosController controller;
  final FocusNode sellerFocus;
  final VoidCallback onIdentified;

  /// Fundo do cartão: escuro e opaco (o que está atrás não aparece por ele), para o texto claro ler bem.
  static const cardColor = Color(0xFF141A22);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        // O troco e o resumo só depois de concluir; ao abrir a tela de venda, só o pedido do vendedor.
        final sale = controller.quoteMode || !controller.sellerLockAfterSale ? null : controller.lastSale;
        final change = sale?.changeCents ?? 0;
        final notice = controller.notice;
        final cashKeys = !controller.quoteMode && controller.operator != null && controller.session != null;
        return PdvAppear(
          offset: Offset.zero,
          child: Material(
            key: const Key('seller-lock'),
            color: Colors.black.withValues(alpha: 0.10),
            child: SafeArea(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(32),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: Container(
                      key: const Key('seller-lock-card'),
                      padding: const EdgeInsets.fromLTRB(32, 28, 32, 24),
                      decoration: BoxDecoration(
                        color: cardColor,
                        borderRadius: BorderRadius.circular(PdvShape.panel),
                        boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 32, offset: Offset(0, 12))],
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (controller.info != null)
                            Text(
                              controller.info!,
                              key: const Key('seller-lock-info'),
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: Colors.white70, fontSize: 18, fontWeight: FontWeight.w600, height: 1.3),
                            ),
                          // Troco em destaque: caixa preta (com a borda clara, para separar do cartão) e letra branca.
                          if (change > 0) ...[
                            const SizedBox(height: 20),
                            Container(
                              key: const Key('seller-lock-change-box'),
                              padding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
                              decoration: BoxDecoration(
                                color: Colors.black,
                                borderRadius: BorderRadius.circular(PdvShape.panel),
                                border: Border.all(color: Colors.white24, width: 2),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  const Text('Troco', textAlign: TextAlign.center, style: TextStyle(color: Colors.white, fontSize: 20)),
                                  const SizedBox(height: 4),
                                  PdvAppear(
                                    offset: Offset.zero,
                                    scale: 0.9,
                                    delay: PdvMotion.fast,
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        formatCents(change),
                                        key: const Key('seller-lock-change'),
                                        textAlign: TextAlign.center,
                                        style: moneyStyle(context, size: 80, color: Colors.white),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          if (notice != null) ...[
                            const SizedBox(height: 20),
                            Container(
                              key: const Key('seller-lock-notice'),
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: const Color(0xFF3A2A00),
                                borderRadius: BorderRadius.circular(PdvShape.field),
                                border: Border.all(color: const Color(0xFFE0A800)),
                              ),
                              child: Text(
                                '${notice.message} ${notice.action}',
                                style: const TextStyle(color: Color(0xFFFFE08A), fontSize: 16, height: 1.3),
                              ),
                            ),
                          ],
                          const SizedBox(height: 28),
                          SellerPanel(controller: controller, focusNode: sellerFocus, onIdentified: onIdentified),
                          if (cashKeys) ...[
                            const SizedBox(height: 20),
                            const Wrap(
                              alignment: WrapAlignment.center,
                              spacing: 10,
                              runSpacing: 10,
                              children: [
                                _LockKey('F6', 'Sangria', Icons.outbox_outlined),
                                _LockKey('F7', 'Suprimento', Icons.move_to_inbox_outlined),
                                _LockKey('F8', 'Fechar caixa', Icons.point_of_sale_outlined),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Tecla que continua valendo com a tela bloqueada: ícone, nome e a tecla, como os botões da barra.
class _LockKey extends StatelessWidget {
  const _LockKey(this.key_, this.label, this.icon);

  final String key_;
  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(PdvShape.button),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 18, color: Colors.white70),
          const SizedBox(width: 8),
          Text(label, style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: Colors.white54),
            ),
            child: Text(key_, style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }
}
