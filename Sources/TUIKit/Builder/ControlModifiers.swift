// Copyright (c) 2026 Bobby Skinner
// SPDX-License-Identifier: MIT
// See the LICENSE file at the repository root for the full text.

// Typed, chainable setters for the controls, so the builder can wire events
// and tweak config inline: `Button("Save") { save() }.style(.tinted)`. Each
// returns the concrete control (a leaf component), so it keeps composing.

public extension Label {
    /// Adds the bold attribute to the label's text.
    ///
    /// - Returns: The label itself, for chaining.
    @discardableResult func bold() -> Self { style.flags.insert(.bold); return self }

    /// Adds the dim attribute to the label's text.
    ///
    /// - Returns: The label itself, for chaining.
    @discardableResult func dim() -> Self { style.flags.insert(.dim); return self }

    /// Sets the text alignment.
    ///
    /// - Parameter alignment: The horizontal alignment of the text within the label's frame.
    /// - Returns: The label itself, for chaining.
    @discardableResult func align(_ alignment: TextAlignment) -> Self { self.alignment = alignment; return self }
}

public extension Button {
    /// Sets the activation handler.
    ///
    /// - Parameter handler: Called each time the button activates. Replaces any earlier handler.
    /// - Returns: The button itself, for chaining.
    @discardableResult func onActivate(_ handler: @escaping () -> Void) -> Self { onActivate = handler; return self }

    /// Sets the visual style (tinted vs. bordered).
    ///
    /// - Parameter style: The visual style to draw the button with.
    /// - Returns: The button itself, for chaining.
    @discardableResult func style(_ style: ControlStyle) -> Self { self.style = style; return self }

    /// Sets the semantic role: a `.default`/`.destructive` button fills as a
    /// pill from its theme slot.
    ///
    /// - Parameter role: The button's semantic role.
    /// - Returns: The button itself, for chaining.
    @discardableResult func role(_ role: Role) -> Self { self.role = role; return self }
}

public extension TextField {
    /// Sets the per-keystroke change handler.
    ///
    /// - Parameter handler: Called with the field's full text after each edit. Replaces any earlier handler.
    /// - Returns: The text field itself, for chaining.
    @discardableResult func onChange(_ handler: @escaping (String) -> Void) -> Self { onChanged = handler; return self }

    /// Sets the Return/submit handler.
    ///
    /// - Parameter handler: Called with the field's text when the user presses Return. Replaces any earlier handler.
    /// - Returns: The text field itself, for chaining.
    @discardableResult func onSubmit(_ handler: @escaping (String) -> Void) -> Self { onSubmit = handler; return self }
}

public extension Checkbox {
    /// Sets the toggle handler.
    ///
    /// - Parameter handler: Called with the new checked state each time the checkbox toggles. Replaces any earlier handler.
    /// - Returns: The checkbox itself, for chaining.
    @discardableResult func onChange(_ handler: @escaping (Bool) -> Void) -> Self { onChange = handler; return self }
}

/// SwiftUI-familiar spelling of `ToggleButton` for the builder.
public typealias Toggle = ToggleButton

public extension ToggleButton {
    /// Sets the toggle handler.
    ///
    /// - Parameter handler: Called with the new on/off state each time the toggle flips. Replaces any earlier handler.
    /// - Returns: The toggle itself, for chaining.
    @discardableResult func onChange(_ handler: @escaping (Bool) -> Void) -> Self { onChange = handler; return self }
}

public extension SegmentedControl {
    /// Sets the selection handler.
    ///
    /// - Parameter handler: Called with the newly selected segment's index. Replaces any earlier handler.
    /// - Returns: The segmented control itself, for chaining.
    @discardableResult func onSelectionChanged(_ handler: @escaping (Int) -> Void) -> Self { onSelectionChanged = handler; return self }
}

public extension RadioGroup {
    /// Sets the selection handler.
    ///
    /// - Parameter handler: Called with the newly selected option's index. Replaces any earlier handler.
    /// - Returns: The radio group itself, for chaining.
    @discardableResult func onSelectionChanged(_ handler: @escaping (Int) -> Void) -> Self { onSelectionChanged = handler; return self }
}

public extension Slider {
    /// Sets the value handler.
    ///
    /// - Parameter handler: Called with the slider's new value. Replaces any earlier handler.
    /// - Returns: The slider itself, for chaining.
    @discardableResult func onValueChanged(_ handler: @escaping (Int) -> Void) -> Self { onValueChanged = handler; return self }
}

public extension Stepper {
    /// Sets the value handler.
    ///
    /// - Parameter handler: Called with the stepper's new value. Replaces any earlier handler.
    /// - Returns: The stepper itself, for chaining.
    @discardableResult func onValueChanged(_ handler: @escaping (Int) -> Void) -> Self { onValueChanged = handler; return self }
}

public extension PopUpButton {
    /// Sets the selection handler.
    ///
    /// - Parameter handler: Called with the newly selected item's index. Replaces any earlier handler.
    /// - Returns: The pop-up button itself, for chaining.
    @discardableResult func onSelectionChanged(_ handler: @escaping (Int) -> Void) -> Self { onSelectionChanged = handler; return self }

    /// Sets the visual style (tinted vs. bordered).
    ///
    /// - Parameter style: The visual style to draw the pop-up button with.
    /// - Returns: The pop-up button itself, for chaining.
    @discardableResult func style(_ style: ControlStyle) -> Self { self.style = style; return self }
}

public extension ListView {
    /// Sets the selection handler.
    ///
    /// - Parameter handler: Called with the newly selected row's index, or `nil` when the selection is cleared. Replaces any earlier handler.
    /// - Returns: The list view itself, for chaining.
    @discardableResult func onSelectionChanged(_ handler: @escaping (Int?) -> Void) -> Self { onSelectionChanged = handler; return self }

    /// Sets the activation handler.
    ///
    /// - Parameter handler: Called with the index of the row the user activates (Return or double-click). Replaces any earlier handler.
    /// - Returns: The list view itself, for chaining.
    @discardableResult func onActivate(_ handler: @escaping (Int) -> Void) -> Self { onActivate = handler; return self }
}
