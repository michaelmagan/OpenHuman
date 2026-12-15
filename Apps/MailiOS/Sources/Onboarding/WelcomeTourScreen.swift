import SwiftUI

struct WelcomeTourScreen: View {
    let phone: PhoneMail
    @State private var flow = OnboardingFlow(store: PhoneOnboarding.store)
    @State private var permissions: PhonePermissionsModel?
    @Environment(\.touch) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                if !flow.isLast { Button("Skip") { close() } }
            }
            .frame(minHeight: 44)
            .padding(.horizontal, theme.gutter)

            TabView(selection: Binding(get: { flow.index }, set: { flow.go(to: $0) })) {
                ForEach(Array(flow.steps.enumerated()), id: \.offset) { offset, step in
                    page(step).tag(offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .animation(reduceMotion ? nil : .snappy, value: flow.index)

            footer
        }
        .background(theme.window.ignoresSafeArea())
        .task { permissions = PhonePermissionsModel(port: PhoneOnboarding.permissions(for: phone)) }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func page(_ step: TourStep) -> some View {
        if step == .permissions, let permissions {
            ScrollView {
                VStack(spacing: theme.tokens.space5) {
                    header(step)
                    PermissionRows(model: permissions)
                }
                .padding(theme.gutter)
            }
        } else {
            ScrollView {
                VStack(spacing: theme.tokens.space6) {
                    header(step)
                    demo(step)
                }
                .padding(theme.gutter)
            }
        }
    }

    private func header(_ step: TourStep) -> some View {
        VStack(spacing: theme.tokens.space3) {
            Image(systemName: step.symbol)
                .font(.system(.largeTitle))
                .foregroundStyle(theme.accent)
                .accessibilityHidden(true)
            Text(step.title)
                .font(theme.title)
                .foregroundStyle(theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(step.line)
                .font(theme.body)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, theme.tokens.space8)
    }

    @ViewBuilder
    private func demo(_ step: TourStep) -> some View {
        switch step {
        case .swipe:
            HStack(spacing: theme.tokens.space3) {
                chip("clock", "Remind me", "Swipe right")
                chip("checkmark", "Done", "Swipe left")
            }
        case .hold:
            chip("ellipsis.circle", "Star, read, trash", "Press and hold")
        case .select:
            chip("checkmark.circle", "Act on many", "Tap Select")
        case .splits:
            chip("rectangle.split.3x1", "Inbox, Other and more", "Swipe the strip")
        default:
            EmptyView()
        }
    }

    private func chip(_ symbol: String, _ title: String, _ hint: String) -> some View {
        VStack(spacing: theme.tokens.space2) {
            Image(systemName: symbol).font(theme.icon).foregroundStyle(theme.accent)
            Text(title).font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
            Text(hint).font(theme.caption).foregroundStyle(theme.textSecondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(theme.tokens.space4)
        .background(RoundedRectangle(cornerRadius: theme.radiusCard).fill(theme.elevated))
        .accessibilityElement(children: .combine)
    }

    private var footer: some View {
        HStack {
            Button("Back") { flow.back() }
                .opacity(flow.canGoBack ? 1 : 0)
                .disabled(!flow.canGoBack)
            Spacer()
            HStack(spacing: theme.tokens.space2) {
                ForEach(flow.steps.indices, id: \.self) { position in
                    Circle()
                        .fill(position == flow.index ? theme.accent : theme.hairline)
                        .frame(width: 7, height: 7)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(flow.index + 1) of \(flow.steps.count)")
            Spacer()
            Button(flow.isLast ? "Done" : "Next") {
                if flow.isLast { close() } else { flow.next() }
            }
            .font(theme.bodyStrong)
        }
        .frame(minHeight: 44)
        .padding(.horizontal, theme.gutter)
        .padding(.bottom, theme.tokens.space3)
    }

    private func close() {
        flow.finish()
        phone.dismiss(.welcomeTour)
    }
}
