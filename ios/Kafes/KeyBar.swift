import UIKit

/// Keys that Windows needs and the on-screen keyboard lacks.
final class KeyBar: UIInputView {
    enum Action {
        case modifier(KeyCode.Modifier)
        case key(UInt16)
        case hide
    }

    private var modifiers: [KeyCode.Modifier: UIButton] = [:]

    var selected: Set<KeyCode.Modifier> = [] {
        didSet { for (modifier, button) in modifiers { button.isSelected = selected.contains(modifier) } }
    }

    init(perform: @escaping (Action) -> Void) {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 48), inputViewStyle: .default)
        // Windows apps of any color show behind it.
        overrideUserInterfaceStyle = .dark
        backgroundColor = .secondarySystemBackground
        allowsSelfSizing = false
        autoresizingMask = .flexibleWidth
        let row = UIStackView()
        row.spacing = 6
        func add(_ title: String?, _ symbol: String?, _ name: String, _ action: Action) -> UIButton {
            var style = UIButton.Configuration.filled()
            style.baseBackgroundColor = .systemGray4
            style.baseForegroundColor = .white
            style.title = title
            style.image = symbol.flatMap { UIImage(systemName: $0) }
            style.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
            let button = UIButton(configuration: style, primaryAction: UIAction { _ in perform(action) })
            button.accessibilityLabel = name
            row.addArrangedSubview(button)
            return button
        }
        _ = add(nil, "keyboard.chevron.compact.down", "Hide keyboard", .hide)
        _ = add("Esc", nil, "Escape", .key(KeyCode.escape))
        _ = add("Tab", nil, "Tab", .key(KeyCode.tab))
        for (title, name, modifier) in [("Ctrl", "Control", KeyCode.Modifier.control), ("Alt", "Alt", .alt),
                                        ("Shift", "Shift", .shift), ("Win", "Windows", .windows)] {
            let button = add(title, nil, name, .modifier(modifier))
            button.configurationUpdateHandler = { button in
                button.configuration?.baseBackgroundColor = button.isSelected ? .systemBlue : .systemGray4
            }
            modifiers[modifier] = button
        }
        // The Start menu opens with the Windows key alone.
        _ = add(nil, "square.grid.2x2.fill", "Start menu", .key(KeyCode.Modifier.windows.rawValue))
        for (symbol, name, code) in [("arrow.left", "Left", KeyCode.left), ("arrow.up", "Up", KeyCode.up),
                                     ("arrow.down", "Down", KeyCode.down), ("arrow.right", "Right", KeyCode.right)] {
            _ = add(nil, symbol, name, .key(code))
        }
        _ = add("Del", nil, "Forward delete", .key(KeyCode.forwardDelete))

        let scroller = UIScrollView()
        scroller.showsHorizontalScrollIndicator = false
        // The camera of a closed iPhone Duo is above the keyboard, not beside it.
        scroller.contentInsetAdjustmentBehavior = .never
        for view in [scroller, row] { view.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(scroller)
        scroller.addSubview(row)
        NSLayoutConstraint.activate([
            scroller.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroller.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroller.topAnchor.constraint(equalTo: topAnchor),
            scroller.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroller.contentLayoutGuide.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: scroller.contentLayoutGuide.trailingAnchor, constant: -8),
            // Only sideways.
            scroller.contentLayoutGuide.heightAnchor.constraint(equalTo: scroller.frameLayoutGuide.heightAnchor),
            row.centerYAnchor.constraint(equalTo: scroller.contentLayoutGuide.centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }
}
