import MailFeatures
import SwiftUI

extension View {
    /// Shows the pickers and confirmations that shared actions raise through `OverlayCenter` (Remind me, label,
    /// move, send later, batch send, get me to zero, the palette) as phone sheets. Attach once, at the root.
    func phoneOverlayBridge(_ phone: PhoneMail, enabled: Bool = true) -> some View {
        modifier(PhoneOverlayBridge(phone: phone, enabled: enabled))
    }
}

struct PhoneOverlayBridge: ViewModifier {
    let phone: PhoneMail
    let enabled: Bool

    private var overlays: OverlayCenter { phone.environment.overlays }

    func body(content: Content) -> some View {
        if enabled {
            content.onChange(of: token) { _, new in
                if new != nil { route() }
            }
        } else {
            content
        }
    }

    private var token: ObjectIdentifier? {
        switch overlays.overlay {
        case .label(let model): ObjectIdentifier(model)
        case .time(let model): ObjectIdentifier(model)
        case .zero(let model): ObjectIdentifier(model)
        case .batchSend(let model): ObjectIdentifier(model)
        case .palette(let palette): ObjectIdentifier(palette)
        case .shortcuts(let model): ObjectIdentifier(model)
        case .ask, .none: nil
        }
    }

    private func route() {
        switch overlays.overlay {
        case .label(let model):
            switch model.mode {
            case .label: show(.labelPicker(model.targets))
            case .move: show(.movePicker(model.targets))
            case .navigate: overlays.overlay = .none
            }
        case .time(let model):
            show(.timePicker(PhoneTimePickRequest(purpose: PhoneTimePurpose(model.kind), threads: model.targets,
                                                  model: model)))
        case .zero:
            show(.getMeToZero)
        case .batchSend:
            show(.batchSend)
        case .palette:
            overlays.dismiss()
            show(.actions(nil))
        case .shortcuts:
            overlays.overlay = .none
        case .ask, .none:
            break
        }
    }

    // Why: over the composer or a sheet the picker is nested; over the actions sheet it replaces that sheet
    private func show(_ sheet: PhoneSheet) {
        if phone.sheet == nil && phone.composer == nil || phone.sheet?.kind == .actions {
            phone.present(sheet)
        } else {
            phone.presentNested(sheet)
        }
    }
}
