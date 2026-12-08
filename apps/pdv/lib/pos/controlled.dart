import 'package:uuid/uuid.dart';

import 'pos_auth.dart';

/// Tipos de receita de controlado (Portaria 344/98 e RDC 471/2021). Os códigos são os da central.
enum PrescriptionType {
  notificationA('notification_a', 'Notificação A (amarela)'),
  notificationB('notification_b', 'Notificação B (azul)'),
  notificationB2('notification_b2', 'Notificação B2'),
  notificationRetinoid('notification_retinoid', 'Notificação de retinoide'),
  notificationThalidomide('notification_thalidomide', 'Notificação de talidomida'),
  specialControl('special_control', 'Receita de controle especial'),
  antimicrobial('antimicrobial', 'Receita de antimicrobiano');

  const PrescriptionType(this.code, this.label);

  final String code;
  final String label;

  bool get isNotification => code.startsWith('notification');

  /// Psicotrópico (listas da Portaria 344): exige o comprador com documento. O antimicrobiano não.
  bool get requiresBuyer => this != antimicrobial;

  /// Número da receita obrigatório: notificação e antimicrobiano.
  bool get requiresNumber => isNotification || this == antimicrobial;

  /// Validade em dias, contados da data da receita: antimicrobiano 10, demais 30 (igual à central).
  int get validDays => this == antimicrobial ? 10 : 30;

  /// Tipo de receita da classe do produto (igual a app.prescription_type_for na central).
  static PrescriptionType forClass(String controlledClass) => switch (controlledClass) {
    'A1' || 'A2' || 'A3' => notificationA,
    'B1' => notificationB,
    'B2' => notificationB2,
    'C2' => notificationRetinoid,
    'C3' => notificationThalidomide,
    'antimicrobial' => antimicrobial,
    _ => specialControl,
  };
}

const prescriberCouncils = ['CRM', 'CRO', 'CRMV', 'COREN', 'CRF', 'RMS'];
const buyerDocumentTypes = {'rg': 'RG', 'cpf': 'CPF', 'cnh': 'CNH', 'passport': 'Passaporte', 'other': 'Outro'};
const brazilianStates = [
  'AC', 'AL', 'AM', 'AP', 'BA', 'CE', 'DF', 'ES', 'GO', 'MA', 'MG', 'MS', 'MT', 'PA', 'PB', 'PE', 'PI', 'PR', 'RJ', 'RN',
  'RO', 'RR', 'RS', 'SC', 'SE', 'SP', 'TO',
];

/// Lote do controlado na cópia local, com o saldo que ainda sobra para esta venda.
class ControlledBatch {
  const ControlledBatch({required this.id, required this.number, required this.expiresOn, required this.availableMilli});

  final String id;
  final String number;
  final String expiresOn;
  final int availableMilli;
}

/// Quanto do item sai de cada lote.
typedef BatchAllocation = ({ControlledBatch batch, int quantityMilli});

/// Divisão sugerida da quantidade entre os lotes: primeiro o lote lido no código de barras
/// ([preferredId]), depois na ordem recebida (FEFO). Sem saldo para tudo, a soma fica abaixo do total.
List<BatchAllocation> suggestBatches(List<ControlledBatch> batches, int quantityMilli, {String? preferredId}) {
  final ordered = [...batches.where((batch) => batch.id == preferredId), ...batches.where((batch) => batch.id != preferredId)];
  final result = <BatchAllocation>[];
  var left = quantityMilli;
  for (final batch in ordered) {
    if (left <= 0) break;
    final take = batch.availableMilli < left ? batch.availableMilli : left;
    if (take <= 0) continue;
    result.add((batch: batch, quantityMilli: take));
    left -= take;
  }
  return result;
}

/// Comprador a partir do cliente da venda: nome, CPF e UF do cadastro. O CPF é emitido pela Receita
/// Federal (órgão RFB). Cliente sem CPF (empresa) não preenche o documento.
void fillBuyerFromCustomer(PrescriptionForm form, Map<String, Object?> customer) {
  final name = (customer['name'] as String?)?.trim() ?? '';
  final document = ((customer['document'] as String?) ?? '').replaceAll(RegExp(r'\D'), '');
  final state = (customer['state'] as String?)?.trim().toUpperCase() ?? '';
  form.buyerName = name;
  if (document.length == 11) {
    form
      ..buyerDocumentType = 'cpf'
      ..buyerDocument = document
      ..buyerIssuer = 'RFB';
  }
  if (brazilianStates.contains(state)) form.buyerState = state;
}

/// Idade em anos completos na data [today], pela data de nascimento (aaaa-mm-dd). Null se não der.
int? ageOn(String? birthDate, DateTime today) {
  final birth = DateTime.tryParse(birthDate ?? '');
  if (birth == null || birth.isAfter(today)) return null;
  var age = today.year - birth.year;
  if (today.month < birth.month || (today.month == birth.month && today.day < birth.day)) age -= 1;
  return age;
}

/// O que o balcão digita da receita, do prescritor, do comprador e do paciente.
class PrescriptionForm {
  PrescriptionForm({
    required this.type,
    this.number = '',
    this.date,
    this.prescriberName = '',
    this.prescriberCouncil = 'CRM',
    this.prescriberNumber = '',
    this.prescriberState = '',
    this.buyerName = '',
    this.buyerDocumentType = 'rg',
    this.buyerDocument = '',
    this.buyerIssuer = '',
    this.buyerState = '',
    this.patientName = '',
    this.patientAge,
    this.patientSex,
  });

  PrescriptionType type;
  String number;
  DateTime? date;
  String prescriberName;
  String prescriberCouncil;
  String prescriberNumber;
  String prescriberState;
  String buyerName;
  String buyerDocumentType;
  String buyerDocument;
  String buyerIssuer;
  String buyerState;
  String patientName;
  int? patientAge;
  String? patientSex;

  /// Nenhum dado do comprador preenchido (vale no antimicrobiano).
  bool get buyerEmpty =>
      [buyerName, buyerDocument, buyerIssuer, buyerState].every((value) => value.trim().isEmpty);

  PrescriptionForm copy() => PrescriptionForm(
    type: type,
    number: number,
    date: date,
    prescriberName: prescriberName,
    prescriberCouncil: prescriberCouncil,
    prescriberNumber: prescriberNumber,
    prescriberState: prescriberState,
    buyerName: buyerName,
    buyerDocumentType: buyerDocumentType,
    buyerDocument: buyerDocument,
    buyerIssuer: buyerIssuer,
    buyerState: buyerState,
    patientName: patientName,
    patientAge: patientAge,
    patientSex: patientSex,
  );
}

/// Receita já lançada em outro item da venda, para o item [type]. Só serve com o mesmo tipo de
/// receita (null se não). A notificação vale para um só medicamento: prescritor, comprador e
/// paciente vêm junto, mas o número e a data da notificação deste item ficam para preencher.
PrescriptionForm? reusePrescription(PrescriptionForm source, PrescriptionType type) {
  if (source.type != type) return null;
  final copy = source.copy();
  if (type.isNotification) {
    copy
      ..number = ''
      ..date = null;
  }
  return copy;
}

final _prescriptionNumber = RegExp(r'^[0-9A-Za-z./-]{1,30}$');
final _councilNumber = RegExp(r'^[0-9A-Za-z-]{1,20}$');
final _document = RegExp(r'^[0-9A-Za-z./-]{3,30}$');

DateTime _day(DateTime value) => DateTime(value.year, value.month, value.day);

/// Campos com problema e o que dizer ao lado de cada um. Vazio: pode liberar.
/// As regras são as mesmas da tabela da central, para a venda não virar conflito.
Map<String, String> prescriptionErrors(PrescriptionForm form, DateTime today) {
  final errors = <String, String>{};
  bool name(String value) => value.trim().length >= 3 && value.trim().length <= 150;
  if (form.type.requiresNumber && !_prescriptionNumber.hasMatch(form.number.trim())) {
    errors['number'] = form.type.isNotification ? 'Informe o número da notificação' : 'Informe o número da receita';
  } else if (form.number.trim().isNotEmpty && !_prescriptionNumber.hasMatch(form.number.trim())) {
    errors['number'] = 'Use só letras, números, ponto, barra e hífen';
  }
  final date = form.date;
  if (date == null) {
    errors['date'] = 'Informe a data da receita';
  } else if (_day(date).isAfter(_day(today))) {
    errors['date'] = 'A data da receita está no futuro';
  } else if (_day(date).add(Duration(days: form.type.validDays)).isBefore(_day(today))) {
    errors['date'] = 'Receita vencida (vale ${form.type.validDays} dias)';
  }
  if (!name(form.prescriberName)) errors['prescriberName'] = 'Informe o nome do prescritor';
  if (!prescriberCouncils.contains(form.prescriberCouncil)) errors['prescriberCouncil'] = 'Escolha o conselho';
  if (!_councilNumber.hasMatch(form.prescriberNumber.trim())) errors['prescriberNumber'] = 'Informe o número no conselho';
  if (!brazilianStates.contains(form.prescriberState)) errors['prescriberState'] = 'Escolha a UF';
  // Antimicrobiano: o comprador é opcional, mas se começar a preencher vai inteiro.
  if (form.type.requiresBuyer || !form.buyerEmpty) {
    if (!name(form.buyerName)) errors['buyerName'] = 'Informe o nome do comprador';
    if (!buyerDocumentTypes.containsKey(form.buyerDocumentType)) errors['buyerDocumentType'] = 'Escolha o documento';
    if (!_document.hasMatch(form.buyerDocument.trim())) errors['buyerDocument'] = 'Informe o número do documento';
    final issuer = form.buyerIssuer.trim();
    if (issuer.length < 2 || issuer.length > 20) errors['buyerIssuer'] = 'Informe o órgão emissor';
    if (!brazilianStates.contains(form.buyerState)) errors['buyerState'] = 'Escolha a UF';
  }
  if (form.patientName.trim().isNotEmpty && !name(form.patientName)) errors['patientName'] = 'Nome do paciente muito curto';
  final age = form.patientAge;
  if (age != null && (age < 0 || age > 130)) errors['patientAge'] = 'Idade inválida';
  if (form.type == PrescriptionType.antimicrobial) {
    if (age == null) errors['patientAge'] = 'Informe a idade do paciente';
    if (form.patientSex == null) errors['patientSex'] = 'Informe o sexo do paciente';
  }
  return errors;
}

/// Liberação do controlado que vai com o item: completa (receita e lote) ou pendente (estoque negativo).
class ControlledRelease {
  ControlledRelease._({
    required this.id,
    required this.pharmacistId,
    required this.pharmacistName,
    this.form,
    this.batch,
    this.pendingReason,
  });

  /// Venda com receita, comprador e lote. Confere os campos (FA986) e a data (FA987).
  factory ControlledRelease.complete({
    required PrescriptionForm form,
    required ControlledBatch batch,
    required LocalUserRef pharmacist,
    required DateTime today,
  }) {
    final errors = prescriptionErrors(form, today);
    if (errors.containsKey('date') && form.date != null) throw const PosException('FA987');
    if (errors.isNotEmpty) throw const PosException('FA986');
    return ControlledRelease._(
      id: const Uuid().v7(),
      pharmacistId: pharmacist.id,
      pharmacistName: pharmacist.name,
      form: form,
      batch: batch,
    );
  }

  /// Venda liberada pelo farmacêutico sem saldo em lote ou com a receita incompleta: os dados do
  /// SNGPC são completados depois, na retaguarda. Com a receita incompleta, o lote já vai escolhido.
  factory ControlledRelease.pending({required String reason, required LocalUserRef pharmacist, ControlledBatch? batch}) {
    final text = reason.trim();
    if (text.isEmpty || text.length > 500) throw const PosException('FA986');
    return ControlledRelease._(
      id: const Uuid().v7(),
      pharmacistId: pharmacist.id,
      pharmacistName: pharmacist.name,
      pendingReason: text,
      batch: batch,
    );
  }

  final String id;
  final String pharmacistId;
  final String pharmacistName;
  final PrescriptionForm? form;
  final ControlledBatch? batch;
  final String? pendingReason;

  bool get isPending => pendingReason != null;

  /// Para guardar a venda em andamento no caixa (e recuperar depois de fechar ou cair): tudo, com o
  /// lote e o farmacêutico. Fica só no banco local, como a venda.
  Map<String, Object?> toSnapshot() {
    final data = form;
    return {
      'id': id,
      'pharmacist_id': pharmacistId,
      'pharmacist_name': pharmacistName,
      'pending_reason': pendingReason,
      if (batch case final b?) 'batch': {'id': b.id, 'number': b.number, 'expires_on': b.expiresOn, 'available': b.availableMilli},
      if (data != null)
        'form': {
          'type': data.type.code, 'number': data.number, 'date': data.date?.toIso8601String(),
          'prescriber_name': data.prescriberName, 'prescriber_council': data.prescriberCouncil,
          'prescriber_number': data.prescriberNumber, 'prescriber_state': data.prescriberState,
          'buyer_name': data.buyerName, 'buyer_document_type': data.buyerDocumentType, 'buyer_document': data.buyerDocument,
          'buyer_issuer': data.buyerIssuer, 'buyer_state': data.buyerState, 'patient_name': data.patientName,
          'patient_age': data.patientAge, 'patient_sex': data.patientSex,
        },
    };
  }

  /// A liberação como foi guardada (sem conferir de novo: já foi conferida quando o farmacêutico liberou).
  factory ControlledRelease.fromSnapshot(Map<String, dynamic> json) {
    final batch = (json['batch'] as Map?)?.cast<String, dynamic>();
    final form = (json['form'] as Map?)?.cast<String, dynamic>();
    return ControlledRelease._(
      id: json['id']! as String,
      pharmacistId: json['pharmacist_id']! as String,
      pharmacistName: json['pharmacist_name']! as String,
      pendingReason: json['pending_reason'] as String?,
      batch: batch == null
          ? null
          : ControlledBatch(
              id: batch['id']! as String, number: batch['number']! as String,
              expiresOn: batch['expires_on']! as String, availableMilli: batch['available']! as int),
      form: form == null
          ? null
          : PrescriptionForm(
              type: PrescriptionType.values.firstWhere((t) => t.code == form['type']),
              number: form['number'] as String? ?? '',
              date: DateTime.tryParse(form['date'] as String? ?? ''),
              prescriberName: form['prescriber_name'] as String? ?? '',
              prescriberCouncil: form['prescriber_council'] as String? ?? 'CRM',
              prescriberNumber: form['prescriber_number'] as String? ?? '',
              prescriberState: form['prescriber_state'] as String? ?? '',
              buyerName: form['buyer_name'] as String? ?? '',
              buyerDocumentType: form['buyer_document_type'] as String? ?? 'rg',
              buyerDocument: form['buyer_document'] as String? ?? '',
              buyerIssuer: form['buyer_issuer'] as String? ?? '',
              buyerState: form['buyer_state'] as String? ?? '',
              patientName: form['patient_name'] as String? ?? '',
              patientAge: form['patient_age'] as int?,
              patientSex: form['patient_sex'] as String?,
            ),
    );
  }

  /// Receita lançada no orçamento (no formato de [toJson]), para o caixa reaproveitar. Devolve null
  /// quando ela não vale mais: receita vencida ou incompleta, ou lote sem saldo ([batch] null).
  /// Ganha um id novo: a do orçamento nunca virou dispensação.
  static ControlledRelease? fromQuote(
    Map<String, dynamic> json, {
    required ControlledBatch? batch,
    required LocalUserRef pharmacist,
    required DateTime today,
  }) {
    String text(String key) => json[key]?.toString() ?? '';
    try {
      if (json['status'] == 'pending') {
        return ControlledRelease.pending(reason: text('pending_reason'), pharmacist: pharmacist, batch: batch);
      }
      if (batch == null) return null;
      final type = PrescriptionType.values.where((t) => t.code == json['prescription_type']).firstOrNull;
      if (type == null) return null;
      final form = PrescriptionForm(
        type: type,
        number: text('prescription_number'),
        date: DateTime.tryParse(text('prescription_date')),
        prescriberName: text('prescriber_name'),
        prescriberCouncil: json['prescriber_council']?.toString() ?? 'CRM',
        prescriberNumber: text('prescriber_number'),
        prescriberState: text('prescriber_state'),
        buyerName: text('buyer_name'),
        buyerDocumentType: json['buyer_document_type']?.toString() ?? 'rg',
        buyerDocument: text('buyer_document'),
        buyerIssuer: text('buyer_issuer'),
        buyerState: text('buyer_state'),
        patientName: text('patient_name'),
        patientAge: int.tryParse(text('patient_age')),
        patientSex: json['patient_sex']?.toString(),
      );
      return ControlledRelease.complete(form: form, batch: batch, pharmacist: pharmacist, today: today);
    } on PosException {
      return null;
    }
  }

  /// Objeto que sobe com o item da venda. Tem dados pessoais: vai só pela outbox, nunca para o log.
  Map<String, Object?> toJson() {
    final data = form;
    if (data == null) {
      return {'id': id, 'status': 'pending', 'pharmacist_id': pharmacistId, 'pending_reason': pendingReason};
    }
    String? optional(String value) => value.trim().isEmpty ? null : value.trim();
    final date = data.date!;
    final buyer = !data.type.requiresBuyer && data.buyerEmpty ? null : data;
    return {
      'id': id,
      'status': 'complete',
      'pharmacist_id': pharmacistId,
      'prescription_type': data.type.code,
      'prescription_number': optional(data.number),
      'prescription_date':
          '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}',
      'prescriber_name': data.prescriberName.trim(),
      'prescriber_council': data.prescriberCouncil,
      'prescriber_number': data.prescriberNumber.trim(),
      'prescriber_state': data.prescriberState,
      'buyer_name': buyer?.buyerName.trim(),
      'buyer_document_type': buyer?.buyerDocumentType,
      'buyer_document': buyer?.buyerDocument.trim(),
      'buyer_issuer': buyer?.buyerIssuer.trim(),
      'buyer_state': buyer?.buyerState,
      'patient_name': optional(data.patientName),
      'patient_age': data.patientAge,
      'patient_sex': data.patientSex,
    };
  }
}

/// Nome de cada campo da receita, para dizer o que falta ("Receita incompleta: falta ...").
const prescriptionFieldLabels = {
  'number': 'número da receita',
  'date': 'data da receita',
  'prescriberName': 'nome do prescritor',
  'prescriberCouncil': 'conselho do prescritor',
  'prescriberNumber': 'número do prescritor no conselho',
  'prescriberState': 'UF do prescritor',
  'buyerName': 'nome do comprador',
  'buyerDocumentType': 'tipo de documento do comprador',
  'buyerDocument': 'documento do comprador',
  'buyerIssuer': 'órgão emissor',
  'buyerState': 'UF do comprador',
  'patientName': 'nome do paciente',
  'patientAge': 'idade do paciente',
  'patientSex': 'sexo do paciente',
};

/// O que falta na receita, em palavras (para o motivo da pendência e para a tela).
String missingPrescriptionText(Map<String, String> errors) =>
    [for (final key in errors.keys) prescriptionFieldLabels[key] ?? key].join(', ');

/// Quem liberou (só o que o item precisa guardar).
typedef LocalUserRef = ({String id, String name});
