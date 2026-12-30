import SwiftUI

/// Keys that Windows needs and the on-screen keyboard lacks.
final class KeyBar: UIInputView {
    enum Action {
        case modifier(KeyCode.Modifier)
        case key(UInt16)
        case shortcut(Character)
        case hide
    }

    private var modifiers: [KeyCode.Modifier: UIButton] = [:]

    var selected: Set<KeyCode.Modifier> = [] {
        didSet { for (modifier, button) in modifiers { button.isSelected = selected.contains(modifier) } }
    }

    init(deck: Bool = false, perform: @escaping (Action) -> Void) {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 60), inputViewStyle: .default)
        // Windows apps of any color show behind it.
        overrideUserInterfaceStyle = .dark
        backgroundColor = .clear
        allowsSelfSizing = false
        autoresizingMask = .flexibleWidth
        let row = UIStackView()
        row.spacing = 2
        func add(_ title: String?, _ symbol: String?, _ name: String, _ action: Action) -> UIButton {
            // The bar is the glass. The keys on it are plain until they are held.
            var style = UIButton.Configuration.plain()
            style.cornerStyle = .capsule
            style.baseForegroundColor = .white
            style.title = title
            style.image = symbol.flatMap { UIImage(systemName: $0) }
            style.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
            let button = UIButton(configuration: style, primaryAction: UIAction { _ in perform(action) })
            button.accessibilityLabel = name
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.isPointerInteractionEnabled = true
            row.addArrangedSubview(button)
            return button
        }
        if !deck { _ = add(nil, "keyboard.chevron.compact.down", "Hide keyboard", .hide) }
        _ = add("Esc", nil, "Escape", .key(KeyCode.escape))
        _ = add("Tab", nil, "Tab", .key(KeyCode.tab))
        for (title, name, modifier) in [("Ctrl", "Control", KeyCode.Modifier.control), ("Alt", "Alt", .alt),
                                        ("Shift", "Shift", .shift), ("Win", "Windows", .windows)] {
            let button = add(title, nil, name, .modifier(modifier))
            button.accessibilityHint = "Applies to the next key or touch. Tap again to release."
            button.configurationUpdateHandler = { button in
                button.configuration?.background.backgroundColor = button.isSelected ? UIColor.white : .clear
                button.configuration?.baseForegroundColor = button.isSelected ? .black : .white
            }
            modifiers[modifier] = button
        }
        if deck {
            _ = add(nil, "doc.on.doc", "Copy", .shortcut("c"))
            _ = add(nil, "clipboard", "Paste", .shortcut("v"))
            _ = add(nil, "arrow.uturn.backward", "Undo", .shortcut("z"))
        }
        // The Start menu opens with the Windows key alone.
        _ = add(nil, "square.grid.2x2.fill", "Start menu", .key(KeyCode.Modifier.windows.rawValue))
        for (symbol, name, code) in [("arrow.left", "Left", KeyCode.left), ("arrow.up", "Up", KeyCode.up),
                                     ("arrow.down", "Down", KeyCode.down), ("arrow.right", "Right", KeyCode.right)] {
            _ = add(nil, symbol, name, .key(code))
        }
        _ = add("Del", nil, "Forward delete", .key(KeyCode.forwardDelete))

        let scroller = UIScrollView()
        scroller.indicatorStyle = .white
        // The camera of a closed iPhone Duo is above the keyboard, not beside it.
        scroller.contentInsetAdjustmentBehavior = .never
        let glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
        let tint = UIColor.black
        if #available(iOS 26, *) {
            let effect = UIGlassEffect(style: .regular)
            effect.tintColor = tint.withAlphaComponent(0.45)
            glass.effect = effect
        } else {
            glass.contentView.backgroundColor = tint.withAlphaComponent(0.35)
        }
        glass.layer.cornerRadius = 24
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        for view in [glass, scroller, row] { view.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(glass)
        glass.contentView.addSubview(scroller)
        scroller.addSubview(row)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            glass.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            glass.heightAnchor.constraint(equalToConstant: 48),
            scroller.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            scroller.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            scroller.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            scroller.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroller.contentLayoutGuide.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: scroller.contentLayoutGuide.trailingAnchor, constant: -8),
            // Only sideways.
            scroller.contentLayoutGuide.heightAnchor.constraint(equalTo: scroller.frameLayoutGuide.heightAnchor),
            row.centerYAnchor.constraint(equalTo: scroller.contentLayoutGuide.centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }
}
