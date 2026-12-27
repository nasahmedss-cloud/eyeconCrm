import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../../providers/app_state_provider.dart';
import '../../data/models/customer_model.dart';
import '../../data/models/frame_model.dart';
import '../../data/models/order_model.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/utils/regional_formatter.dart';
import '../../core/network/api_exceptions.dart';
import '../../widgets/app_card.dart';
import '../auth/presentation/auth_controller.dart';
import '../../core/widgets/shop_logo_view.dart';
import 'post_sale_success_dialog.dart';

const _uuid = Uuid();

class LensProductOption {
  final String id;
  final String name;
  final double price;

  const LensProductOption({
    required this.id,
    required this.name,
    required this.price,
  });

  String get displayName => '$name (${RegionalFormatter.formatCurrency(price)})';

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is LensProductOption && other.id == id);

  @override
  int get hashCode => id.hashCode;
}

class NewSaleModal extends ConsumerStatefulWidget {
  final VoidCallback onOrderCreated;
  final CustomerModel? initialCustomer;

  const NewSaleModal({
    super.key,
    required this.onOrderCreated,
    this.initialCustomer,
  });

  @override
  ConsumerState<NewSaleModal> createState() => _NewSaleModalState();
}

class _SaleLineItem {
  final String keyId;
  String category;
  final TextEditingController nameCtrl;
  final TextEditingController qtyCtrl;
  final TextEditingController priceCtrl;
  final TextEditingController discountCtrl;
  String discountType; // 'amount' (₹) or 'percent' (%)
  FrameModel? selectedFrame;
  String? productId;

  _SaleLineItem({
    required this.keyId,
    required this.category,
    String name = '',
    int qty = 1,
    double? price,
    double discountValue = 0.0,
    this.discountType = 'amount',
    this.selectedFrame,
    this.productId,
  })  : nameCtrl = TextEditingController(text: name),
        qtyCtrl = TextEditingController(text: qty.toString()),
        priceCtrl = TextEditingController(
          text: price != null && price > 0
              ? (price == price.roundToDouble()
                  ? price.toStringAsFixed(0)
                  : price.toStringAsFixed(2))
              : '',
        ),
        discountCtrl = TextEditingController(
          text: discountValue > 0
              ? (discountValue == discountValue.roundToDouble()
                  ? discountValue.toStringAsFixed(0)
                  : discountValue.toStringAsFixed(2))
              : '0',
        );

  int get qty {
    final parsed = int.tryParse(qtyCtrl.text.trim()) ?? 1;
    return parsed < 1 ? 1 : parsed;
  }

  double get unitPrice {
    final parsed = double.tryParse(priceCtrl.text.trim()) ?? 0.0;
    return parsed < 0 ? 0.0 : parsed;
  }

  double get discountValue {
    final parsed = double.tryParse(discountCtrl.text.trim()) ?? 0.0;
    return parsed < 0 ? 0.0 : parsed;
  }

  double get lineGross => double.parse((unitPrice * qty).toStringAsFixed(2));

  double get discountAmount {
    if (lineGross <= 0 || discountValue <= 0) return 0.0;
    if (discountType == 'percent') {
      final pct = discountValue.clamp(0.0, 100.0);
      return double.parse((lineGross * (pct / 100.0)).toStringAsFixed(2));
    }
    return double.parse(discountValue.clamp(0.0, lineGross).toStringAsFixed(2));
  }

  double get finalPrice =>
      double.parse((lineGross - discountAmount).clamp(0.0, double.infinity).toStringAsFixed(2));

  bool get hasNameOrPrice => nameCtrl.text.trim().isNotEmpty || unitPrice > 0;

  void attachListener(VoidCallback listener) {
    nameCtrl.addListener(listener);
    qtyCtrl.addListener(listener);
    priceCtrl.addListener(listener);
    discountCtrl.addListener(listener);
  }

  void dispose(VoidCallback listener) {
    nameCtrl.removeListener(listener);
    qtyCtrl.removeListener(listener);
    priceCtrl.removeListener(listener);
    discountCtrl.removeListener(listener);
    nameCtrl.dispose();
    qtyCtrl.dispose();
    priceCtrl.dispose();
    discountCtrl.dispose();
  }
}

class _NewSaleModalState extends ConsumerState<NewSaleModal> {
  OrderModel? _createdOrder;

  // Live bill creation timestamp initialized from current system time (Asia/Kolkata)
  late final DateTime _billCreationTime;

  // 1. Customer Name — REQUIRED
  final _customerNameCtrl = TextEditingController();
  // 2. Phone Number — OPTIONAL
  final _phoneCtrl = TextEditingController();
  // Address — OPTIONAL
  final _addressCtrl = TextEditingController();

  // Dynamic Purchased Items (supports multiple frames, lenses, coatings, accessories)
  final List<_SaleLineItem> _lineItems = [];
  bool _applyGst = false;

  // Advance Paid — OPTIONAL, default ₹0
  final _advancePaidCtrl = TextEditingController(text: '0');

  // Auto-calculated totals
  double _grossSubtotal = 0.0;
  double _totalDiscount = 0.0;
  double _taxAmount = 0.0;
  double _netTotal = 0.0;
  double _balanceDue = 0.0;

  // Eye Prescription fields
  final _rxRightSph = TextEditingController();
  final _rxRightCyl = TextEditingController();
  final _rxRightAxis = TextEditingController();
  final _rxRightVision = TextEditingController();
  final _rxRightAdd = TextEditingController();
  final _rxLeftSph = TextEditingController();
  final _rxLeftCyl = TextEditingController();
  final _rxLeftAxis = TextEditingController();
  final _rxLeftVision = TextEditingController();
  final _rxLeftAdd = TextEditingController();

  // Sign dropdown states for SPH, CYL, ADD
  String _rxRightSphSign = '+';
  String _rxRightCylSign = '−';
  String _rxRightAddSign = '+';
  String _rxLeftSphSign = '+';
  String _rxLeftCylSign = '−';
  String _rxLeftAddSign = '+';

  // Optional selection models
  CustomerModel? _selectedCustomer;

  PaymentMethod _paymentMethod = PaymentMethod.cash;
  bool _isSubmitting = false;

  double get _gstRate {
    final rate = ref.read(appStateProvider).shopProfile.defaultGstRate;
    return rate > 0 ? rate : 18.0;
  }

  _SaleLineItem _createLineItem({
    required String category,
    String name = '',
    int qty = 1,
    double? price,
    double discountValue = 0.0,
    String discountType = 'amount',
    FrameModel? selectedFrame,
    String? productId,
  }) {
    final item = _SaleLineItem(
      keyId: _uuid.v4().substring(0, 8),
      category: category,
      name: name,
      qty: qty,
      price: price,
      discountValue: discountValue,
      discountType: discountType,
      selectedFrame: selectedFrame,
      productId: productId,
    );
    item.attachListener(_recalculateTotals);
    return item;
  }

  void _addLineItem(String category) {
    setState(() {
      _lineItems.add(_createLineItem(category: category));
      _recalculateTotals();
    });
  }

  void _removeLineItem(int index) {
    if (_lineItems.length <= 1) return;
    setState(() {
      final removed = _lineItems.removeAt(index);
      removed.dispose(_recalculateTotals);
      _recalculateTotals();
    });
  }

  (String, String) _splitSignAndMagnitude(String raw, {String defaultSign = '+'}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return (defaultSign, '');
    }
    if (trimmed.startsWith('-') || trimmed.startsWith('−') || trimmed.startsWith('–')) {
      return ('−', trimmed.substring(1).trim());
    }
    if (trimmed.startsWith('+')) {
      return ('+', trimmed.substring(1).trim());
    }
    return (defaultSign, trimmed);
  }

  String _combineSignAndMagnitude(String sign, String magnitude) {
    final cleanMag = magnitude.trim().replaceAll(RegExp(r'^[+\-−–]'), '').trim();
    if (cleanMag.isEmpty) return '';
    final asciiSign = (sign == '−' || sign == '-') ? '-' : '+';
    return '$asciiSign$cleanMag';
  }

  void _clearPrescriptionFields() {
    _rxRightSph.clear();
    _rxRightCyl.clear();
    _rxRightAxis.clear();
    _rxRightVision.clear();
    _rxRightAdd.clear();
    _rxLeftSph.clear();
    _rxLeftCyl.clear();
    _rxLeftAxis.clear();
    _rxLeftVision.clear();
    _rxLeftAdd.clear();
    _rxRightSphSign = '+';
    _rxRightCylSign = '−';
    _rxRightAddSign = '+';
    _rxLeftSphSign = '+';
    _rxLeftCylSign = '−';
    _rxLeftAddSign = '+';
  }

  void _applyCustomerPrescription(CustomerModel c) {
    if (c.prescription != null) {
      final r = c.prescription!.rightEye;
      final l = c.prescription!.leftEye;

      final (rSphSign, rSphMag) = _splitSignAndMagnitude(r.sph, defaultSign: '+');
      final (rCylSign, rCylMag) = _splitSignAndMagnitude(r.cyl, defaultSign: '−');
      final (rAddSign, rAddMag) = _splitSignAndMagnitude(r.add, defaultSign: '+');

      final (lSphSign, lSphMag) = _splitSignAndMagnitude(l.sph, defaultSign: '+');
      final (lCylSign, lCylMag) = _splitSignAndMagnitude(l.cyl, defaultSign: '−');
      final (lAddSign, lAddMag) = _splitSignAndMagnitude(l.add, defaultSign: '+');

      setState(() {
        _rxRightSphSign = rSphSign;
        _rxRightSph.text = rSphMag;

        _rxRightCylSign = rCylSign;
        _rxRightCyl.text = rCylMag;

        _rxRightAxis.text = r.axis.replaceAll('°', '');

        _rxRightVision.text = r.vision;

        _rxRightAddSign = rAddSign;
        _rxRightAdd.text = rAddMag;

        _rxLeftSphSign = lSphSign;
        _rxLeftSph.text = lSphMag;

        _rxLeftCylSign = lCylSign;
        _rxLeftCyl.text = lCylMag;

        _rxLeftAxis.text = l.axis.replaceAll('°', '');

        _rxLeftVision.text = l.vision;

        _rxLeftAddSign = lAddSign;
        _rxLeftAdd.text = lAddMag;
      });
    } else {
      setState(() {
        _clearPrescriptionFields();
      });
    }
  }

  late final String _activeIdempotencyKey;
  CustomerModel? _matchingPhoneCustomer;

  void _onCustomerNameChanged() {
    if (_selectedCustomer != null && _customerNameCtrl.text.trim() != _selectedCustomer!.name.trim()) {
      setState(() {
        _selectedCustomer = null;
      });
    }
  }

  void _onPhoneChanged() {
    if (_selectedCustomer != null) {
      if (_matchingPhoneCustomer != null) setState(() => _matchingPhoneCustomer = null);
      return;
    }
    final raw = _phoneCtrl.text.trim().replaceAll(RegExp(r'\s+'), '');
    if (raw.length >= 7) {
      final customers = ref.read(appStateProvider).customers;
      final match = customers.cast<CustomerModel?>().firstWhere(
        (c) => c != null && c.phone.replaceAll(RegExp(r'\s+'), '') == raw,
        orElse: () => null,
      );
      if (match != _matchingPhoneCustomer) {
        setState(() => _matchingPhoneCustomer = match);
      }
    } else if (_matchingPhoneCustomer != null) {
      setState(() => _matchingPhoneCustomer = null);
    }
  }

  @override
  void initState() {
    super.initState();
    _billCreationTime = DateTime.now();
    _activeIdempotencyKey = 'pos_${DateTime.now().millisecondsSinceEpoch}_${_uuid.v4().substring(0, 8)}';

    final frames = ref.read(appStateProvider).frames;

    if (widget.initialCustomer != null) {
      _selectedCustomer = widget.initialCustomer;
      _customerNameCtrl.text = _selectedCustomer!.name;
      _phoneCtrl.text = _selectedCustomer!.phone;
      _addressCtrl.text = _selectedCustomer!.address;
      _applyCustomerPrescription(_selectedCustomer!);
    } else {
      _selectedCustomer = null;
      _customerNameCtrl.text = '';
      _phoneCtrl.text = '';
      _addressCtrl.text = '';
      _clearPrescriptionFields();
    }

    if (frames.isNotEmpty) {
      final firstFrame = frames.first;
      _lineItems.add(
        _createLineItem(
          category: 'Frame',
          name: '${firstFrame.brand} ${firstFrame.name}'.trim(),
          price: firstFrame.sellingPrice,
          selectedFrame: firstFrame,
          productId: firstFrame.id,
        ),
      );
    } else {
      _lineItems.add(_createLineItem(category: 'Frame'));
    }
    _lineItems.add(_createLineItem(category: 'Lens'));

    _recalculateTotals();

    _advancePaidCtrl.addListener(_recalculateTotals);
    _customerNameCtrl.addListener(_onCustomerNameChanged);
    _phoneCtrl.addListener(_onPhoneChanged);
  }

  void _recalculateTotals() {
    double gross = 0.0;
    double disc = 0.0;
    for (final it in _lineItems) {
      gross += it.lineGross;
      disc += it.discountAmount;
    }
    gross = double.parse(gross.toStringAsFixed(2));
    disc = double.parse(disc.clamp(0.0, gross).toStringAsFixed(2));
    final taxable = (gross - disc).clamp(0.0, double.infinity);
    final tax = _applyGst
        ? double.parse((taxable * (_gstRate / 100.0)).toStringAsFixed(2))
        : 0.0;
    final net = double.parse((taxable + tax).toStringAsFixed(2));
    final advance = double.tryParse(_advancePaidCtrl.text.trim()) ?? 0.0;
    final bal = double.parse((net - advance).clamp(0.0, double.infinity).toStringAsFixed(2));

    if (!mounted) {
      _grossSubtotal = gross;
      _totalDiscount = disc;
      _taxAmount = tax;
      _netTotal = net;
      _balanceDue = bal;
      return;
    }
    setState(() {
      _grossSubtotal = gross;
      _totalDiscount = disc;
      _taxAmount = tax;
      _netTotal = net;
      _balanceDue = bal;
    });
  }

  @override
  void dispose() {
    _advancePaidCtrl.removeListener(_recalculateTotals);
    _customerNameCtrl.removeListener(_onCustomerNameChanged);
    _phoneCtrl.removeListener(_onPhoneChanged);
    for (final it in _lineItems) {
      it.dispose(_recalculateTotals);
    }
    _customerNameCtrl.dispose();
    _phoneCtrl.dispose();
    _addressCtrl.dispose();
    _advancePaidCtrl.dispose();
    _rxRightSph.dispose();
    _rxRightCyl.dispose();
    _rxRightAxis.dispose();
    _rxRightVision.dispose();
    _rxRightAdd.dispose();
    _rxLeftSph.dispose();
    _rxLeftCyl.dispose();
    _rxLeftAxis.dispose();
    _rxLeftVision.dispose();
    _rxLeftAdd.dispose();
    super.dispose();
  }


  Future<void> _completeSale() async {
    if (_isSubmitting) return;

    final customerName = _customerNameCtrl.text.trim();
    if (customerName.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Customer Name is required.')),
      );
      return;
    }

    final activeItems = _lineItems.where((it) => it.unitPrice > 0 || it.nameCtrl.text.trim().isNotEmpty).toList();
    if (activeItems.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please add at least one frame or lens item with a price.')),
      );
      return;
    }

    for (final it in activeItems) {
      if (it.discountType == 'percent' && it.discountValue > 100) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Discount % for "${it.nameCtrl.text.trim().isEmpty ? it.category : it.nameCtrl.text.trim()}" cannot exceed 100%.')),
        );
        return;
      }
      if (it.discountType == 'amount' && it.discountValue > it.lineGross) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Discount (₹) for "${it.nameCtrl.text.trim().isEmpty ? it.category : it.nameCtrl.text.trim()}" cannot exceed its price.')),
        );
        return;
      }
    }

    _recalculateTotals();
    final totalCost = _netTotal;
    if (totalCost <= 0 && _grossSubtotal <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Total amount must be greater than ₹0.')),
      );
      return;
    }

    final advancePaid = double.tryParse(_advancePaidCtrl.text.trim()) ?? 0.0;
    if (advancePaid < 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Advance Paid cannot be negative.')),
      );
      return;
    }

    if (advancePaid > totalCost) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Advance Paid cannot exceed Total Amount.')),
      );
      return;
    }

    final rightSph = _combineSignAndMagnitude(_rxRightSphSign, _rxRightSph.text);
    final rightCyl = _combineSignAndMagnitude(_rxRightCylSign, _rxRightCyl.text);
    final rightAxis = _rxRightAxis.text.trim();
    final rightVision = _rxRightVision.text.trim();
    final rightAdd = _combineSignAndMagnitude(_rxRightAddSign, _rxRightAdd.text);

    final leftSph = _combineSignAndMagnitude(_rxLeftSphSign, _rxLeftSph.text);
    final leftCyl = _combineSignAndMagnitude(_rxLeftCylSign, _rxLeftCyl.text);
    final leftAxis = _rxLeftAxis.text.trim();
    final leftVision = _rxLeftVision.text.trim();
    final leftAdd = _combineSignAndMagnitude(_rxLeftAddSign, _rxLeftAdd.text);

    if (rightAxis.isNotEmpty) {
      final val = int.tryParse(rightAxis);
      if (val == null || val < 0 || val > 180) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Right Eye Axis must be a numeric value between 0 and 180.')),
        );
        return;
      }
    }

    if (leftAxis.isNotEmpty) {
      final val = int.tryParse(leftAxis);
      if (val == null || val < 0 || val > 180) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Left Eye Axis must be a numeric value between 0 and 180.')),
        );
        return;
      }
    }

    setState(() => _isSubmitting = true);

    final balanceDue = (totalCost - advancePaid).clamp(0.0, double.infinity);
    final phone = _phoneCtrl.text.trim();
    final address = _addressCtrl.text.trim();

    final itemsPayload = activeItems.map((it) {
      final title = it.nameCtrl.text.trim().isNotEmpty ? it.nameCtrl.text.trim() : it.category;
      return {
        'title': title,
        'category': it.category,
        'quantity': it.qty,
        'price': it.unitPrice,
        'discountType': it.discountType,
        'discountValue': it.discountValue,
        'discountAmount': it.discountAmount,
        'finalPrice': it.finalPrice,
        if (it.productId != null && it.productId!.isNotEmpty) 'productId': it.productId,
      };
    }).toList();

    final frame = activeItems
        .where((i) => i.category == 'Frame' && i.nameCtrl.text.trim().isNotEmpty)
        .map((i) => i.nameCtrl.text.trim())
        .join(', ');
    final lens = activeItems
        .where((i) => i.category == 'Lens' && i.nameCtrl.text.trim().isNotEmpty)
        .map((i) => i.nameCtrl.text.trim())
        .join(', ');

    Map<String, dynamic>? prescriptionPayload;
    final hasRxInput = rightSph.isNotEmpty ||
        rightCyl.isNotEmpty ||
        rightAxis.isNotEmpty ||
        rightVision.isNotEmpty ||
        rightAdd.isNotEmpty ||
        leftSph.isNotEmpty ||
        leftCyl.isNotEmpty ||
        leftAxis.isNotEmpty ||
        leftVision.isNotEmpty ||
        leftAdd.isNotEmpty;

    if (hasRxInput) {
      prescriptionPayload = {
        'sphRight': rightSph,
        'cylRight': rightCyl,
        'axisRight': rightAxis,
        'visionRight': rightVision,
        'addRight': rightAdd,
        'sphLeft': leftSph,
        'cylLeft': leftCyl,
        'axisLeft': leftAxis,
        'visionLeft': leftVision,
        'addLeft': leftAdd,
        'pd': _selectedCustomer?.prescription?.rightEye.pd ?? '',
        'doctorName': _selectedCustomer?.prescription?.doctorName ?? '',
        'rightEye': {
          'sph': rightSph,
          'cyl': rightCyl,
          'axis': rightAxis,
          'vision': rightVision,
          'add': rightAdd,
          'pd': _selectedCustomer?.prescription?.rightEye.pd ?? '',
        },
        'leftEye': {
          'sph': leftSph,
          'cyl': leftCyl,
          'axis': leftAxis,
          'vision': leftVision,
          'add': leftAdd,
          'pd': _selectedCustomer?.prescription?.leftEye.pd ?? '',
        },
      };
    } else if (_selectedCustomer?.prescription != null) {
      prescriptionPayload = _selectedCustomer!.prescription!.toJson();
    }

    try {
      final client = ref.read(apiClientProvider);
      final salePayload = {
        if (_selectedCustomer != null && _selectedCustomer!.id.isNotEmpty)
          'customerId': _selectedCustomer!.id,
        'customerName': customerName,
        'customerPhone': phone,
        'customerAddress': address,
        'address': address,
        if (prescriptionPayload != null && prescriptionPayload.isNotEmpty)
          'prescription': prescriptionPayload,
        'frameName': frame,
        'lensName': lens,
        'items': itemsPayload,
        'totalCost': totalCost,
        'advancePaid': advancePaid,
        'balanceDue': balanceDue,
        'subtotal': _grossSubtotal,
        'discount': _totalDiscount,
        'applyGst': _applyGst,
        'taxRate': _applyGst ? _gstRate : 0.0,
        'paidAmount': advancePaid,
        'paymentMethod': _paymentMethod.name.toLowerCase(),
        'idempotencyKey': _activeIdempotencyKey,
      };

      final response = await client.post('/sales', body: salePayload);
      Map<String, dynamic>? orderData;
      if (response is Map<String, dynamic>) {
        if (response['order'] is Map<String, dynamic>) {
          orderData = response['order'] as Map<String, dynamic>;
        } else if (response['data'] is Map<String, dynamic> && response['data']['order'] is Map<String, dynamic>) {
          orderData = response['data']['order'] as Map<String, dynamic>;
        }
      }

      if (orderData != null) {
        final serverSavedOrder = OrderModel.fromJson(orderData);
        ref.read(appStateProvider.notifier).createOrder(serverSavedOrder, customerAddress: address);
        // Refresh live shop data to guarantee instant customer & inventory synchronization
        await ref.read(appStateProvider.notifier).loadShopDataFromBackend(client);
        if (mounted) {
          setState(() {
            _isSubmitting = false;
            _createdOrder = serverSavedOrder;
          });
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Bill ${serverSavedOrder.invoiceNumber} created successfully!'),
              backgroundColor: AppColors.success,
            ),
          );
        }
        return;
      }

      throw const ApiException(
        statusCode: 500,
        code: 'INVALID_SERVER_RESPONSE',
        message: 'Backend did not return verified sale document',
      );
    } catch (e) {
      setState(() => _isSubmitting = false);
      final errorMsg = e is ApiException ? e.message : e.toString();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Billing error: $errorMsg'),
            backgroundColor: AppColors.error,
          ),
        );
      }
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_createdOrder != null) {
      return PostSaleSuccessDialog(
        order: _createdOrder!,
        onDone: () {
          Navigator.pop(context);
          widget.onOrderCreated();
        },
      );
    }

    final appState = ref.watch(appStateProvider);
    final screenWidth = MediaQuery.of(context).size.width;
    final screenHeight = MediaQuery.of(context).size.height;
    final isMobile = screenWidth < 768;

    final availableCustomers = appState.customers;
    final availableFrames = appState.frames;
    final currentGstRate = appState.shopProfile.defaultGstRate > 0
        ? appState.shopProfile.defaultGstRate
        : 18.0;
    final parsedAdvance = double.tryParse(_advancePaidCtrl.text.trim()) ?? 0.0;

    Widget leftForm = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 8. Bill Date & Time — Live with Asia/Kolkata display formatting
        Container(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md, vertical: AppSpacing.sm),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: AppSpacing.borderRadiusSm,
            border: Border.all(color: AppColors.border),
          ),
          child: Row(
            children: [
              const Icon(Icons.access_time_rounded, size: 16, color: AppColors.accent),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  'Bill Date & Time: ${RegionalFormatter.formatDateTime(_billCreationTime)} (Asia/Kolkata)',
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.primaryText),
                  maxLines: 2,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.md),

        // 1 & 2. Customer Information (Customer Name REQUIRED, Phone OPTIONAL)
        const Text(
          '1. CUSTOMER INFORMATION',
          style: TextStyle(fontWeight: FontWeight.bold, color: AppColors.accent, fontSize: 11),
        ),
        const SizedBox(height: AppSpacing.xs),
        if (isMobile) ...[
          TextFormField(
            controller: _customerNameCtrl,
            decoration: const InputDecoration(
              labelText: 'Customer Name *',
              hintText: 'Enter customer name',
              prefixIcon: Icon(Icons.person_outline_rounded, size: 18),
              contentPadding: EdgeInsets.all(AppSpacing.md),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          TextFormField(
            controller: _phoneCtrl,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(
              labelText: 'Phone Number (Optional)',
              hintText: 'Enter mobile number',
              prefixIcon: Icon(Icons.phone_outlined, size: 18),
              contentPadding: EdgeInsets.all(AppSpacing.md),
            ),
          ),
        ] else
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 3,
                child: TextFormField(
                  controller: _customerNameCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Customer Name *',
                    hintText: 'Enter customer name',
                    prefixIcon: Icon(Icons.person_outline_rounded, size: 18),
                    contentPadding: EdgeInsets.all(AppSpacing.md),
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                flex: 2,
                child: TextFormField(
                  controller: _phoneCtrl,
                  keyboardType: TextInputType.phone,
                  decoration: const InputDecoration(
                    labelText: 'Phone Number (Optional)',
                    hintText: 'Optional',
                    prefixIcon: Icon(Icons.phone_outlined, size: 18),
                    contentPadding: EdgeInsets.all(AppSpacing.md),
                  ),
                ),
              ),
            ],
          ),
        if (_matchingPhoneCustomer != null && _selectedCustomer == null) ...[
          const SizedBox(height: AppSpacing.xs),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm, vertical: AppSpacing.xs),
            decoration: BoxDecoration(
              color: AppColors.accent.withValues(alpha: 0.12),
              borderRadius: AppSpacing.borderRadiusSm,
              border: Border.all(color: AppColors.accent.withValues(alpha: 0.4)),
            ),
            child: Row(
              children: [
                const Icon(Icons.person_search_rounded, size: 16, color: AppColors.accent),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    'Customer "${_matchingPhoneCustomer!.name}" already has mobile "${_phoneCtrl.text.trim()}".',
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: AppColors.primaryText),
                  ),
                ),
                TextButton(
                  onPressed: () {
                    setState(() {
                      _selectedCustomer = _matchingPhoneCustomer;
                      _customerNameCtrl.text = _matchingPhoneCustomer!.name;
                      _phoneCtrl.text = _matchingPhoneCustomer!.phone;
                      _addressCtrl.text = _matchingPhoneCustomer!.address;
                      _applyCustomerPrescription(_matchingPhoneCustomer!);
                      _matchingPhoneCustomer = null;
                    });
                  },
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
                  ),
                  child: const Text('Select Customer', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.accent)),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.xs),
        TextFormField(
          controller: _addressCtrl,
          decoration: const InputDecoration(
            labelText: 'Address (Optional)',
            hintText: 'Enter customer address',
            prefixIcon: Icon(Icons.location_on_outlined, size: 18),
            contentPadding: EdgeInsets.all(AppSpacing.md),
          ),
        ),
        if (availableCustomers.isNotEmpty) ...[
          const SizedBox(height: AppSpacing.xs),
          Row(
            children: [
              const Text('Or select existing: ', style: TextStyle(fontSize: 11, color: AppColors.secondaryText)),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                child: DropdownButton<CustomerModel?>(
                  isDense: true,
                  isExpanded: true,
                  hint: const Text('Choose customer...', style: TextStyle(fontSize: 11, color: AppColors.accent)),
                  value: availableCustomers.contains(_selectedCustomer) ? _selectedCustomer : null,
                  dropdownColor: AppColors.surfaceElevated,
                  underline: const SizedBox(),
                  items: [
                    const DropdownMenuItem<CustomerModel?>(
                      value: null,
                      child: Text(
                        '＋ New Customer / Walk-in',
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.accent),
                      ),
                    ),
                    ...availableCustomers.map((c) {
                      return DropdownMenuItem<CustomerModel?>(
                        value: c,
                        child: Text(
                          '${c.name} (${c.phone.isEmpty ? "No phone" : c.phone})',
                          style: const TextStyle(fontSize: 11, color: AppColors.primaryText),
                          overflow: TextOverflow.ellipsis,
                        ),
                      );
                    }),
                  ],
                  onChanged: (c) {
                    setState(() {
                      if (c == null) {
                        _selectedCustomer = null;
                        _customerNameCtrl.clear();
                        _phoneCtrl.clear();
                        _addressCtrl.clear();
                        _clearPrescriptionFields();
                      } else {
                        _selectedCustomer = c;
                        _customerNameCtrl.text = c.name;
                        _phoneCtrl.text = c.phone;
                        _addressCtrl.text = c.address;
                        _applyCustomerPrescription(c);
                      }
                    });
                  },
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: AppSpacing.md),

        // 2 & 3. Dynamic Purchased Items (Multiple Frames, Lenses & Per-Item Discounts)
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Expanded(
              child: Text(
                '2. FRAMES, LENSES & ITEM DISCOUNTS',
                style: TextStyle(fontWeight: FontWeight.bold, color: AppColors.accent, fontSize: 11),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Wrap(
              spacing: 6,
              children: [
                _buildAddItemChip(
                  label: '+ Frame',
                  icon: Icons.remove_red_eye_outlined,
                  onTap: () => _addLineItem('Frame'),
                ),
                _buildAddItemChip(
                  label: '+ Lens',
                  icon: Icons.lens_outlined,
                  onTap: () => _addLineItem('Lens'),
                ),
                _buildAddItemChip(
                  label: '+ Item',
                  icon: Icons.add_circle_outline_rounded,
                  onTap: () => _addLineItem('Accessory'),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        ...List.generate(_lineItems.length, (index) {
          return _buildLineItemCard(
            index: index,
            item: _lineItems[index],
            availableFrames: availableFrames,
            isMobile: isMobile,
          );
        }),
        const SizedBox(height: AppSpacing.md),

        // 4. Eye Prescription Section — Directly Connected in POS
        Container(
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: AppSpacing.borderRadiusSm,
            border: Border.all(color: AppColors.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(Icons.remove_red_eye_rounded, size: 16, color: AppColors.accent),
                  SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      '4. EYE PRESCRIPTION (OPTIONAL)',
                      style: TextStyle(fontWeight: FontWeight.bold, color: AppColors.accent, fontSize: 11),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              if (isMobile) ...[
                _buildMobileEyeCard(
                  label: 'RE — Right Eye',
                  accentColor: AppColors.accent,
                  sphSign: _rxRightSphSign,
                  onSphSignChanged: (s) => setState(() => _rxRightSphSign = s ?? '+'),
                  sphController: _rxRightSph,
                  cylSign: _rxRightCylSign,
                  onCylSignChanged: (s) => setState(() => _rxRightCylSign = s ?? '−'),
                  cylController: _rxRightCyl,
                  axisController: _rxRightAxis,
                  visionController: _rxRightVision,
                  addSign: _rxRightAddSign,
                  onAddSignChanged: (s) => setState(() => _rxRightAddSign = s ?? '+'),
                  addController: _rxRightAdd,
                ),
                const SizedBox(height: AppSpacing.sm),
                _buildMobileEyeCard(
                  label: 'LE — Left Eye',
                  accentColor: AppColors.success,
                  sphSign: _rxLeftSphSign,
                  onSphSignChanged: (s) => setState(() => _rxLeftSphSign = s ?? '+'),
                  sphController: _rxLeftSph,
                  cylSign: _rxLeftCylSign,
                  onCylSignChanged: (s) => setState(() => _rxLeftCylSign = s ?? '−'),
                  cylController: _rxLeftCyl,
                  axisController: _rxLeftAxis,
                  visionController: _rxLeftVision,
                  addSign: _rxLeftAddSign,
                  onAddSignChanged: (s) => setState(() => _rxLeftAddSign = s ?? '+'),
                  addController: _rxLeftAdd,
                ),
              ] else ...[
                // Table Header
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  decoration: BoxDecoration(
                    color: AppColors.surfaceElevated,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: const Row(
                    children: [
                      SizedBox(width: 32, child: Text('Eye', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.secondaryText))),
                      SizedBox(width: 6),
                      Expanded(child: Text('SPH', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.secondaryText))),
                      SizedBox(width: 6),
                      Expanded(child: Text('CYL', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.secondaryText))),
                      SizedBox(width: 6),
                      Expanded(child: Text('Axis (°)', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.secondaryText))),
                      SizedBox(width: 6),
                      Expanded(child: Text('Vision', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.secondaryText))),
                      SizedBox(width: 6),
                      Expanded(child: Text('ADD', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.secondaryText))),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
                // Row 1: RE — Right Eye
                Row(
                  children: [
                    const SizedBox(
                      width: 32,
                      child: Text('RE', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppColors.accent)),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildPowerCell(
                        sign: _rxRightSphSign,
                        onSignChanged: (s) => setState(() => _rxRightSphSign = s ?? '+'),
                        controller: _rxRightSph,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildPowerCell(
                        sign: _rxRightCylSign,
                        onSignChanged: (s) => setState(() => _rxRightCylSign = s ?? '−'),
                        controller: _rxRightCyl,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildAxisCell(controller: _rxRightAxis),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildVisionCell(controller: _rxRightVision),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildPowerCell(
                        sign: _rxRightAddSign,
                        onSignChanged: (s) => setState(() => _rxRightAddSign = s ?? '+'),
                        controller: _rxRightAdd,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                // Row 2: LE — Left Eye
                Row(
                  children: [
                    const SizedBox(
                      width: 32,
                      child: Text('LE', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppColors.success)),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildPowerCell(
                        sign: _rxLeftSphSign,
                        onSignChanged: (s) => setState(() => _rxLeftSphSign = s ?? '+'),
                        controller: _rxLeftSph,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildPowerCell(
                        sign: _rxLeftCylSign,
                        onSignChanged: (s) => setState(() => _rxLeftCylSign = s ?? '−'),
                        controller: _rxLeftCyl,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildAxisCell(controller: _rxLeftAxis),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildVisionCell(controller: _rxLeftVision),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: _buildPowerCell(
                        sign: _rxLeftAddSign,
                        onSignChanged: (s) => setState(() => _rxLeftAddSign = s ?? '+'),
                        controller: _rxLeftAdd,
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.md),

        // 5 & 6. Billing Calculations (Auto-calculated from item prices & discounts)
        const Text(
          '5. BILLING & PAYMENT',
          style: TextStyle(fontWeight: FontWeight.bold, color: AppColors.accent, fontSize: 11),
        ),
        const SizedBox(height: AppSpacing.xs),
        // GST Toggle Bar
        Container(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md, vertical: 6),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: AppSpacing.borderRadiusSm,
            border: Border.all(color: AppColors.border),
          ),
          child: Row(
            children: [
              const Icon(Icons.receipt_long_outlined, size: 16, color: AppColors.accent),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  'Apply GST (${currentGstRate.toStringAsFixed(0)}%) on discounted total',
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: AppColors.primaryText),
                ),
              ),
              Switch(
                value: _applyGst,
                activeThumbColor: AppColors.accent,
                onChanged: (val) {
                  setState(() {
                    _applyGst = val;
                    _recalculateTotals();
                  });
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        TextFormField(
          controller: _advancePaidCtrl,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(
            labelText: 'Amount Paid / Advance (₹)',
            hintText: 'Default 0',
            prefixIcon: Icon(Icons.payments_outlined, size: 18),
            contentPadding: EdgeInsets.all(AppSpacing.md),
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            _buildQuickPayChip(
              label: 'Full Paid',
              onTap: () {
                _advancePaidCtrl.text = _netTotal == _netTotal.roundToDouble()
                    ? _netTotal.toStringAsFixed(0)
                    : _netTotal.toStringAsFixed(2);
              },
            ),
            _buildQuickPayChip(
              label: '50% Advance',
              onTap: () {
                final half = _netTotal / 2;
                _advancePaidCtrl.text = half == half.roundToDouble()
                    ? half.toStringAsFixed(0)
                    : half.toStringAsFixed(2);
              },
            ),
            _buildQuickPayChip(
              label: 'Unpaid (₹0)',
              onTap: () => _advancePaidCtrl.text = '0',
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),

        // 7. Balance Due — Auto-calculated badge
        Container(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md, vertical: AppSpacing.sm + 2),
          decoration: BoxDecoration(
            color: _balanceDue <= 0 ? AppColors.success.withValues(alpha: 0.12) : AppColors.warning.withValues(alpha: 0.12),
            borderRadius: AppSpacing.borderRadiusSm,
            border: Border.all(
              color: _balanceDue <= 0 ? AppColors.success.withValues(alpha: 0.3) : AppColors.warning.withValues(alpha: 0.3),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Row(
                  children: [
                    Icon(
                      _balanceDue <= 0 ? Icons.check_circle_outline_rounded : Icons.account_balance_wallet_outlined,
                      size: 16,
                      color: _balanceDue <= 0 ? AppColors.success : AppColors.warning,
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    const Flexible(
                      child: Text(
                        'Balance Due (Auto-calculated):',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.primaryText),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(
                RegionalFormatter.formatCurrency(_balanceDue),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                  color: _balanceDue <= 0 ? AppColors.success : AppColors.warning,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.md),

        // Payment Method Dropdown
        DropdownButtonFormField<PaymentMethod>(
          initialValue: _paymentMethod,
          isExpanded: true,
          dropdownColor: AppColors.surfaceElevated,
          decoration: const InputDecoration(
            labelText: 'Payment Method',
            contentPadding: EdgeInsets.all(AppSpacing.md),
          ),
          items: PaymentMethod.values
              .map((m) => DropdownMenuItem(value: m, child: Text(m.name.toUpperCase())))
              .toList(),
          onChanged: (m) => setState(() => _paymentMethod = m!),
        ),
      ],
    );

    Widget rightSummary = AppCard(
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('Bill Summary', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15, color: AppColors.primaryText)),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: (_balanceDue <= 0 && _netTotal > 0)
                      ? const Color(0xFF22C55E).withValues(alpha: 0.16)
                      : parsedAdvance > 0
                          ? AppColors.warning.withValues(alpha: 0.16)
                          : AppColors.error.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  (_balanceDue <= 0 && _netTotal > 0)
                      ? 'PAID'
                      : parsedAdvance > 0
                          ? 'PARTIAL'
                          : 'UNPAID',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                    color: (_balanceDue <= 0 && _netTotal > 0)
                        ? const Color(0xFF22C55E)
                        : parsedAdvance > 0
                            ? AppColors.warning
                            : AppColors.error,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          _buildSummaryRow(
            'Customer',
            _customerNameCtrl.text.trim().isEmpty ? 'Walk-in Customer' : _customerNameCtrl.text.trim(),
          ),
          _buildSummaryRow(
            'Phone',
            _phoneCtrl.text.trim().isEmpty ? 'Not provided' : _phoneCtrl.text.trim(),
          ),
          if (_rxRightSph.text.trim().isNotEmpty || _rxLeftSph.text.trim().isNotEmpty)
            _buildSummaryRow(
              'Prescription (Rx)',
              'RE: ${_rxRightSph.text.trim().isEmpty ? "—" : _rxRightSph.text.trim()} | LE: ${_rxLeftSph.text.trim().isEmpty ? "—" : _rxLeftSph.text.trim()}',
              color: AppColors.accent,
            ),
          const Divider(color: AppColors.border),
          ..._lineItems.where((it) => it.hasNameOrPrice).map((it) {
            final label = it.nameCtrl.text.trim().isNotEmpty ? it.nameCtrl.text.trim() : it.category;
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          '${it.qty}× $label (${it.category})',
                          style: const TextStyle(fontSize: 11.5, color: AppColors.primaryText, fontWeight: FontWeight.w500),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        RegionalFormatter.formatCurrency(it.finalPrice),
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.primaryText),
                      ),
                    ],
                  ),
                  if (it.discountAmount > 0)
                    Text(
                      'Orig ${RegionalFormatter.formatCurrency(it.lineGross)}  •  Disc -${RegionalFormatter.formatCurrency(it.discountAmount)}${it.discountType == 'percent' ? ' (${it.discountValue.toStringAsFixed(it.discountValue == it.discountValue.roundToDouble() ? 0 : 1)}%)' : ''}',
                      style: const TextStyle(fontSize: 10, color: Color(0xFF22C55E)),
                    ),
                ],
              ),
            );
          }),
          const Divider(color: AppColors.border),
          _buildSummaryRow('Subtotal (Original)', RegionalFormatter.formatCurrency(_grossSubtotal)),
          _buildSummaryRow(
            'Total Discount',
            _totalDiscount > 0
                ? '- ${RegionalFormatter.formatCurrency(_totalDiscount)}'
                : '₹0.00',
            color: _totalDiscount > 0 ? const Color(0xFF22C55E) : AppColors.secondaryText,
          ),
          if (_applyGst)
            _buildSummaryRow(
              'GST (${currentGstRate.toStringAsFixed(0)}%)',
              RegionalFormatter.formatCurrency(_taxAmount),
            ),
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF082B68),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'TOTAL AMOUNT',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.white, letterSpacing: 0.4),
                ),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      RegionalFormatter.formatCurrency(_netTotal),
                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          _buildSummaryRow(
            'Amount Paid',
            RegionalFormatter.formatCurrency(parsedAdvance),
            color: const Color(0xFF22C55E),
          ),
          _buildSummaryRow(
            'Balance Due',
            RegionalFormatter.formatCurrency(_balanceDue),
            color: _balanceDue > 0 ? AppColors.warning : const Color(0xFF22C55E),
          ),
        ],
      ),
    );

    return Dialog(
      insetPadding: isMobile
          ? const EdgeInsets.symmetric(horizontal: 10, vertical: 16)
          : const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      backgroundColor: AppColors.surfaceElevated,
      shape: RoundedRectangleBorder(borderRadius: AppSpacing.borderRadiusLg, side: const BorderSide(color: AppColors.border)),
      child: Container(
        width: screenWidth > 900 ? 880 : screenWidth * 0.96,
        height: isMobile ? screenHeight * 0.92 : null,
        padding: EdgeInsets.all(isMobile ? AppSpacing.md : AppSpacing.xl),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        const ShopLogoView(width: 40, height: 32, fit: BoxFit.contain),
                        const SizedBox(width: AppSpacing.md),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('New POS Billing Wizard', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: AppColors.primaryText)),
                              Text('Simple bill form with live Kolkata timestamp and automatic balance calculation', style: TextStyle(fontSize: 11, color: AppColors.secondaryText), maxLines: 2),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, color: AppColors.secondaryText),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.lg),
              if (isMobile) ...[
                leftForm,
                const SizedBox(height: AppSpacing.lg),
                rightSummary,
              ] else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 3, child: leftForm),
                    const SizedBox(width: AppSpacing.xl),
                    Expanded(flex: 2, child: rightSummary),
                  ],
                ),
              const SizedBox(height: AppSpacing.xl),
              if (isMobile)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ElevatedButton.icon(
                      onPressed: _isSubmitting ? null : _completeSale,
                      icon: _isSubmitting
                          ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black))
                          : const Icon(Icons.check_circle_rounded, size: 18),
                      label: Text(_isSubmitting ? 'Processing Bill...' : 'Complete Sale & Generate Bill'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.accent,
                        foregroundColor: Colors.black,
                        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg, vertical: AppSpacing.md),
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    TextButton(
                      onPressed: _isSubmitting ? null : () => Navigator.pop(context),
                      child: const Text('Cancel'),
                    ),
                  ],
                )
              else
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _isSubmitting ? null : () => Navigator.pop(context),
                      child: const Text('Cancel'),
                    ),
                    const SizedBox(width: AppSpacing.md),
                    ElevatedButton.icon(
                      onPressed: _isSubmitting ? null : _completeSale,
                      icon: _isSubmitting
                          ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black))
                          : const Icon(Icons.check_circle_rounded, size: 18),
                      label: Text(_isSubmitting ? 'Processing Bill...' : 'Complete Sale & Generate Bill'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.accent,
                        foregroundColor: Colors.black,
                        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl, vertical: AppSpacing.md),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAddItemChip({
    required String label,
    required IconData icon,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: AppColors.accent.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.accent.withValues(alpha: 0.4)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12, color: AppColors.accent),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: AppColors.accent),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQuickPayChip({
    required String label,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: AppColors.border),
        ),
        child: Text(
          label,
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppColors.accent),
        ),
      ),
    );
  }

  Widget _buildLineItemCard({
    required int index,
    required _SaleLineItem item,
    required List<FrameModel> availableFrames,
    required bool isMobile,
  }) {
    const categories = ['Frame', 'Lens', 'Coating', 'Accessory', 'Service', 'General'];
    final isFrame = item.category == 'Frame';
    final hasDiscount = item.discountAmount > 0;

    return Container(
      key: ValueKey(item.keyId),
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      padding: const EdgeInsets.all(AppSpacing.sm + 2),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: AppSpacing.borderRadiusSm,
        border: Border.all(
          color: isFrame ? const Color(0xFF1765D1).withValues(alpha: 0.35) : AppColors.border,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Row 1: Category selector + Stock Picker (for Frame) + Delete button
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0xFF1765D1).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: categories.contains(item.category) ? item.category : 'General',
                    isDense: true,
                    dropdownColor: AppColors.surfaceElevated,
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: AppColors.accent),
                    items: categories
                        .map((cat) => DropdownMenuItem(value: cat, child: Text(cat)))
                        .toList(),
                    onChanged: (cat) {
                      if (cat == null) return;
                      setState(() {
                        item.category = cat;
                        if (cat != 'Frame') {
                          item.selectedFrame = null;
                          item.productId = null;
                        }
                      });
                    },
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (isFrame && availableFrames.isNotEmpty)
                Expanded(
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<FrameModel>(
                      isDense: true,
                      isExpanded: true,
                      hint: const Text('Pick frame from stock...', style: TextStyle(fontSize: 11, color: AppColors.secondaryText)),
                      value: availableFrames.contains(item.selectedFrame) ? item.selectedFrame : null,
                      dropdownColor: AppColors.surfaceElevated,
                      items: availableFrames.map((f) {
                        return DropdownMenuItem(
                          value: f,
                          child: Text(
                            '${f.brand} ${f.name} (₹${f.sellingPrice.toStringAsFixed(0)})',
                            style: const TextStyle(fontSize: 11, color: AppColors.primaryText),
                            overflow: TextOverflow.ellipsis,
                          ),
                        );
                      }).toList(),
                      onChanged: (f) {
                        if (f == null) return;
                        setState(() {
                          item.selectedFrame = f;
                          item.productId = f.id;
                          item.nameCtrl.text = '${f.brand} ${f.name}'.trim();
                          item.priceCtrl.text = f.sellingPrice == f.sellingPrice.roundToDouble()
                              ? f.sellingPrice.toStringAsFixed(0)
                              : f.sellingPrice.toStringAsFixed(2);
                          _recalculateTotals();
                        });
                      },
                    ),
                  ),
                )
              else
                const Spacer(),
              if (_lineItems.length > 1)
                IconButton(
                  tooltip: 'Remove item',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  icon: const Icon(Icons.delete_outline_rounded, size: 17, color: AppColors.error),
                  onPressed: () => _removeLineItem(index),
                ),
            ],
          ),
          const SizedBox(height: 8),

          // Row 2: Description
          TextFormField(
            controller: item.nameCtrl,
            style: const TextStyle(fontSize: 12.5),
            decoration: InputDecoration(
              labelText: '${item.category} Name / Description',
              hintText: isFrame
                  ? 'e.g. Ray-Ban Aviator RB3025'
                  : item.category == 'Lens'
                      ? 'e.g. Progressive Blue Block'
                      : 'Enter item description',
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            ),
          ),
          const SizedBox(height: 8),

          // Row 3: Qty, Original Price, Discount (₹ / % toggle)
          if (isMobile) ...[
            Row(
              children: [
                SizedBox(
                  width: 68,
                  child: TextFormField(
                    controller: item.qtyCtrl,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12.5),
                    decoration: const InputDecoration(
                      labelText: 'Qty',
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextFormField(
                    controller: item.priceCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    style: const TextStyle(fontSize: 12.5),
                    decoration: const InputDecoration(
                      labelText: 'Price (₹)',
                      hintText: '0',
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            _buildDiscountInputRow(item),
          ] else
            Row(
              children: [
                SizedBox(
                  width: 62,
                  child: TextFormField(
                    controller: item.qtyCtrl,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12.5),
                    decoration: const InputDecoration(
                      labelText: 'Qty',
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: TextFormField(
                    controller: item.priceCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    style: const TextStyle(fontSize: 12.5),
                    decoration: const InputDecoration(
                      labelText: 'Price (₹)',
                      hintText: '0',
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 3,
                  child: _buildDiscountInputRow(item),
                ),
              ],
            ),

          // Row 4: Live Line Final Price strip
          if (item.unitPrice > 0) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: hasDiscount
                    ? const Color(0xFF22C55E).withValues(alpha: 0.10)
                    : AppColors.background,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Text(
                      hasDiscount
                          ? 'Original: ${RegionalFormatter.formatCurrency(item.lineGross)}  •  Discount: -${RegionalFormatter.formatCurrency(item.discountAmount)}${item.discountType == 'percent' ? ' (${item.discountValue.toStringAsFixed(item.discountValue == item.discountValue.roundToDouble() ? 0 : 1)}%)' : ''}'
                          : 'Original: ${RegionalFormatter.formatCurrency(item.lineGross)}',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w500,
                        color: hasDiscount ? const Color(0xFF22C55E) : AppColors.secondaryText,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'Final: ${RegionalFormatter.formatCurrency(item.finalPrice)}',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.bold,
                      color: AppColors.primaryText,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDiscountInputRow(_SaleLineItem item) {
    return Row(
      children: [
        Expanded(
          child: TextFormField(
            controller: item.discountCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: const TextStyle(fontSize: 12.5),
            decoration: InputDecoration(
              labelText: item.discountType == 'percent' ? 'Discount (%)' : 'Discount (₹)',
              hintText: '0',
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Container(
          height: 36,
          decoration: BoxDecoration(
            color: AppColors.background,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: AppColors.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildDiscTypeBtn(
                label: '₹',
                selected: item.discountType == 'amount',
                onTap: () {
                  setState(() {
                    item.discountType = 'amount';
                    _recalculateTotals();
                  });
                },
              ),
              _buildDiscTypeBtn(
                label: '%',
                selected: item.discountType == 'percent',
                onTap: () {
                  setState(() {
                    item.discountType = 'percent';
                    _recalculateTotals();
                  });
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDiscTypeBtn({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(5),
      child: Container(
        width: 30,
        height: double.infinity,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF1765D1) : Colors.transparent,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.bold,
            color: selected ? Colors.white : AppColors.secondaryText,
          ),
        ),
      ),
    );
  }

  Widget _buildMobileEyeCard({
    required String label,
    required Color accentColor,
    required String sphSign,
    required ValueChanged<String?> onSphSignChanged,
    required TextEditingController sphController,
    required String cylSign,
    required ValueChanged<String?> onCylSignChanged,
    required TextEditingController cylController,
    required TextEditingController axisController,
    required TextEditingController visionController,
    required String addSign,
    required ValueChanged<String?> onAddSignChanged,
    required TextEditingController addController,
  }) {
    return Container(
      padding: const EdgeInsets.all(AppSpacing.sm),
      decoration: BoxDecoration(
        color: AppColors.background,
        borderRadius: AppSpacing.borderRadiusSm,
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: accentColor),
          ),
          const SizedBox(height: AppSpacing.xs),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('SPH', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: AppColors.secondaryText)),
                    const SizedBox(height: 3),
                    _buildPowerCell(sign: sphSign, onSignChanged: onSphSignChanged, controller: sphController),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('CYL', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: AppColors.secondaryText)),
                    const SizedBox(height: 3),
                    _buildPowerCell(sign: cylSign, onSignChanged: onCylSignChanged, controller: cylController),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Row(
            children: [
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Axis (°)', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: AppColors.secondaryText)),
                    const SizedBox(height: 3),
                    _buildAxisCell(controller: axisController),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Vision', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: AppColors.secondaryText)),
                    const SizedBox(height: 3),
                    _buildVisionCell(controller: visionController),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('ADD', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: AppColors.secondaryText)),
                    const SizedBox(height: 3),
                    _buildPowerCell(sign: addSign, onSignChanged: onAddSignChanged, controller: addController),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPowerCell({
    required String sign,
    required ValueChanged<String?> onSignChanged,
    required TextEditingController controller,
  }) {
    final activeSign = (sign == '−' || sign == '-') ? '−' : '+';
    return Container(
      height: 38,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        children: [
          Container(
            width: 36,
            height: double.infinity,
            alignment: Alignment.center,
            decoration: const BoxDecoration(
              border: Border(right: BorderSide(color: AppColors.border)),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: activeSign,
                isDense: true,
                iconSize: 12,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: AppColors.primaryText,
                ),
                dropdownColor: AppColors.surfaceElevated,
                items: const [
                  DropdownMenuItem(
                    value: '+',
                    child: Text('+', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  ),
                  DropdownMenuItem(
                    value: '−',
                    child: Text('−', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  ),
                ],
                onChanged: onSignChanged,
              ),
            ),
          ),
          Expanded(
            child: TextFormField(
              controller: controller,
              keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: false),
              style: const TextStyle(fontSize: 12),
              decoration: const InputDecoration(
                isDense: true,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 8),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVisionCell({
    required TextEditingController controller,
  }) {
    return Container(
      height: 38,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppColors.border),
      ),
      child: TextFormField(
        controller: controller,
        keyboardType: TextInputType.text,
        style: const TextStyle(fontSize: 12),
        decoration: const InputDecoration(
          isDense: true,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        ),
      ),
    );
  }

  Widget _buildAxisCell({
    required TextEditingController controller,
  }) {
    return Container(
      height: 38,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppColors.border),
      ),
      child: TextFormField(
        controller: controller,
        keyboardType: const TextInputType.numberWithOptions(decimal: false, signed: false),
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(3),
        ],
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 12),
        decoration: const InputDecoration(
          hintText: '0–180',
          hintStyle: TextStyle(fontSize: 10.5, color: AppColors.secondaryText),
          isDense: true,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        ),
      ),
    );
  }

  Widget _buildSummaryRow(String label, String value, {Color? color}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Text(
              label,
              style: const TextStyle(fontSize: 12.5, color: AppColors.secondaryText),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Flexible(
            child: Text(
              value,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: color ?? AppColors.primaryText),
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.end,
            ),
          ),
        ],
      ),
    );
  }
}
