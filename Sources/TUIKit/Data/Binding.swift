// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

import Foundation

/// A non-reactive two-way connection to a value: read it, write it. No
/// observation — it is pulled/pushed at explicit moments (`load()`/`save()`)
/// or, opt-in, on edit.
public struct Binding<Value> {
    /// Reads the current value.
    public let get: () -> Value

    /// Writes a new value.
    public let set: (Value) -> Void

    /// Creates a binding from get/set closures (use for value-type models).
    ///
    /// - Parameters:
    ///   - get: Returns the current value; called each time the binding is read.
    ///   - set: Stores a new value; called each time the binding is written.
    public init(get: @escaping () -> Value, set: @escaping (Value) -> Void) {
        self.get = get
        self.set = set
    }
}

/// `$model.property` bindings for a reference-type model, with no macro.
///
/// ```swift
/// let form = ProfileForm()          // a class
/// let $form = Bindings(form)
/// field.bind($form.name)            // Binding<String> to form.name
/// ```
@dynamicMemberLookup
public struct Bindings<Root: AnyObject> {
    private let root: Root

    /// Wraps a reference-type model.
    ///
    /// - Parameter root: The model object whose properties the bindings read and write. It is held strongly.
    public init(_ root: Root) {
        self.root = root
    }

    /// A binding to one writable property of the model.
    public subscript<Value>(dynamicMember keyPath: ReferenceWritableKeyPath<Root, Value>) -> Binding<Value> {
        let root = self.root
        return Binding(get: { root[keyPath: keyPath] }, set: { root[keyPath: keyPath] = $0 })
    }
}

/// A control's installed binding, type-erased so `load()`/`save()` can walk the
/// tree. `pull` sends model→control (silently); `push` sends control→model.
struct FieldBinding {
    let pull: () -> Void
    let push: () -> Void
}

/// A control whose value can be bound to a model.
@MainActor
public protocol Bindable: TUIView {
    /// The bound value type.
    associatedtype Value

    /// Binds the control's value to a `Binding`, optionally pushing on edit.
    ///
    /// Installing a binding does not copy anything yet: call `load()` to fill the control from the model and
    /// `save()` to write it back.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    func bind(_ binding: Binding<Value>, live: Bool) -> Self
}

public extension Bindable {
    /// Binds without live push (the default; sync via `load()`/`save()`).
    ///
    /// - Parameter binding: The model value to connect.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    func bind(_ binding: Binding<Value>) -> Self {
        bind(binding, live: false)
    }

    /// Binds directly to a writable key path of a reference-type model.
    ///
    /// - Parameters:
    ///   - root: The model object that owns the property. The binding holds it strongly.
    ///   - keyPath: The writable property to connect.
    ///   - live: `true` also pushes the control's value into the property each time the user changes it; defaults to `false`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    func bind<Root: AnyObject>(
        _ root: Root,
        _ keyPath: ReferenceWritableKeyPath<Root, Value>,
        live: Bool = false
    ) -> Self {
        bind(Binding(get: { root[keyPath: keyPath] }, set: { root[keyPath: keyPath] = $0 }), live: live)
    }
}

extension TUIView {
    // Stores the type-erased binding for tree-wide sync.
    func setFieldBinding(pull: @escaping () -> Void, push: @escaping () -> Void) {
        fieldBinding = FieldBinding(pull: pull, push: push)
    }
}

public extension TUIView {
    /// Pulls every binding in the subtree: model → controls (silently).
    /// Idempotent — safe to call repeatedly.
    func load() {
        forEachBinding { $0.pull() }
    }

    /// Pushes every binding in the subtree: controls → model. Idempotent.
    func save() {
        forEachBinding { $0.push() }
    }

    private func forEachBinding(_ body: (FieldBinding) -> Void) {
        if let fieldBinding {
            body(fieldBinding)
        }

        for child in subviews {
            child.forEachBinding(body)
        }
    }
}

// MARK: - Per-control bindings
//
// Each control conforms to `Bindable`, wiring: pull (silent setter), push
// (read value), and — for `live` — a wrap of its existing change event so the
// user's handler still runs.

extension TextField: Bindable {
    /// Binds the field's text to `binding`; `live` also pushes on every edit.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<String>, live: Bool) -> TextField {
        setFieldBinding(pull: { [weak self] in self?.setText(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.text) } })
        if live { let prev = onChanged; onChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension ComboBox: Bindable {
    /// Binds the combo box's text to `binding`; `live` also pushes on every edit.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<String>, live: Bool) -> ComboBox {
        setFieldBinding(pull: { [weak self] in self?.setText(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.text) } })
        if live { let prev = onChanged; onChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension SyntaxTextView: Bindable {
    /// Binds the editor's text to `binding`; `live` also pushes on every edit.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<String>, live: Bool) -> SyntaxTextView {
        setFieldBinding(pull: { [weak self] in self?.setText(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.text) } })
        if live { let prev = onChanged; onChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension TextView: Bindable {
    /// Binds the text view's text to `binding`; `live` also pushes on every edit.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<String>, live: Bool) -> TextView {
        setFieldBinding(pull: { [weak self] in self?.setText(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.text) } })
        if live { let prev = onChanged; onChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension PathControl: Bindable {
    /// Binds the control's path to `binding`; `live` also pushes on every selection.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<String>, live: Bool) -> PathControl {
        setFieldBinding(pull: { [weak self] in self?.setPath(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.path) } })
        if live { let prev = onPathSelected; onPathSelected = { binding.set($0); prev($0) } }
        return self
    }
}

extension Label: Bindable {
    /// Binds the label's text to `binding` (display-only: no live push).
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: Ignored: a label is display-only, so it never pushes.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<String>, live: Bool) -> Label {
        setFieldBinding(pull: { [weak self] in self?.text = binding.get() },
                        push: { [weak self] in self.map { binding.set($0.text) } })
        return self   // display-only: no live event
    }
}

extension Checkbox: Bindable {
    /// Binds the checkbox's checked state to `binding`; `live` also pushes on every toggle.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Bool>, live: Bool) -> Checkbox {
        setFieldBinding(pull: { [weak self] in self?.setChecked(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.isChecked) } })
        if live { let prev = onChange; onChange = { binding.set($0); prev($0) } }
        return self
    }
}

extension ToggleButton: Bindable {
    /// Binds the button's on state to `binding`; `live` also pushes on every toggle.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Bool>, live: Bool) -> ToggleButton {
        setFieldBinding(pull: { [weak self] in self?.setOn(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.isOn) } })
        if live { let prev = onChange; onChange = { binding.set($0); prev($0) } }
        return self
    }
}

extension Slider: Bindable {
    /// Binds the slider's value to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Int>, live: Bool) -> Slider {
        setFieldBinding(pull: { [weak self] in self?.setValue(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.value) } })
        if live { let prev = onValueChanged; onValueChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension Stepper: Bindable {
    /// Binds the stepper's value to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Int>, live: Bool) -> Stepper {
        setFieldBinding(pull: { [weak self] in self?.setValue(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.value) } })
        if live { let prev = onValueChanged; onValueChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension LevelIndicator: Bindable {
    /// Binds the indicator's value to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Int>, live: Bool) -> LevelIndicator {
        setFieldBinding(pull: { [weak self] in self?.setValue(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.value) } })
        if live { let prev = onValueChanged; onValueChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension TabView: Bindable {
    /// Binds the selected tab index to `binding`; `live` also pushes on every switch.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Int>, live: Bool) -> TabView {
        setFieldBinding(pull: { [weak self] in self?.select(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.selectedIndex) } })
        if live { let prev = onSelectionChanged; onSelectionChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension SegmentedControl: Bindable {
    /// Binds the selected segment index to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Int?>, live: Bool) -> SegmentedControl {
        setFieldBinding(pull: { [weak self] in binding.get().map { self?.select($0) } },
                        push: { [weak self] in self.map { binding.set($0.selectedIndex) } })
        if live { let prev = onSelectionChanged; onSelectionChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension RadioGroup: Bindable {
    /// Binds the selected button index to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Int?>, live: Bool) -> RadioGroup {
        setFieldBinding(pull: { [weak self] in binding.get().map { self?.select($0) } },
                        push: { [weak self] in self.map { binding.set($0.selectedIndex) } })
        if live { let prev = onSelectionChanged; onSelectionChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension PopUpButton: Bindable {
    /// Binds the selected item index to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Int?>, live: Bool) -> PopUpButton {
        setFieldBinding(pull: { [weak self] in self?.select(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.selectedIndex) } })
        if live { let prev = onSelectionChanged; onSelectionChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension ListView: Bindable {
    /// Binds the selected row index to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Int?>, live: Bool) -> ListView {
        setFieldBinding(pull: { [weak self] in self?.select(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.selectedIndex) } })
        if live { let prev = onSelectionChanged; onSelectionChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension TableView: Bindable {
    /// Binds the selected row index to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Int?>, live: Bool) -> TableView {
        setFieldBinding(pull: { [weak self] in self?.select(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.selectedIndex) } })
        if live { let prev = onSelectionChanged; onSelectionChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension DatePicker: Bindable {
    /// Binds the picker's date to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<Date>, live: Bool) -> DatePicker {
        setFieldBinding(pull: { [weak self] in self?.setDate(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.date) } })
        if live { let prev = onDateChanged; onDateChanged = { binding.set($0); prev($0) } }
        return self
    }
}

extension ColorPicker: Bindable {
    /// Binds the picker's color to `binding`; `live` also pushes on every change.
    ///
    /// - Parameters:
    ///   - binding: The model value to connect; `load()` copies it into the control and `save()` copies the control's value back.
    ///   - live: `true` also pushes the control's value into `binding` each time the user changes it; `false` leaves pushing to `save()`.
    /// - Returns: The control itself, for chaining.
    @discardableResult
    public func bind(_ binding: Binding<TerminalColor>, live: Bool) -> ColorPicker {
        setFieldBinding(pull: { [weak self] in self?.setColor(binding.get()) },
                        push: { [weak self] in self.map { binding.set($0.color) } })
        if live { let prev = onColorChanged; onColorChanged = { binding.set($0); prev($0) } }
        return self
    }
}
