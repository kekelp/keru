use crate as keru;
use keru::*;
use keru::node_library::*;

/// A type that a [`RadioButtons`] group can select from, usually a fieldless enum.
pub trait RadioOptions: Copy + PartialEq + 'static {
    /// All the options, in the order they are shown.
    const OPTIONS: &'static [Self];
    /// The text label shown next to the option's radio button.
    fn label(&self) -> &str;
}

/// A group of radio buttons that selects one value of a [`RadioOptions`].
pub struct RadioButtons<T: RadioOptions> {
    /// The direction in which the buttons are stacked.
    pub axis: Axis,
    _marker: std::marker::PhantomData<T>,
}

impl<T: RadioOptions> RadioButtons<T> {
    pub fn new() -> Self {
        Self { axis: Axis::Y, _marker: std::marker::PhantomData }
    }

    /// Stack the buttons horizontally.
    pub fn horizontal(mut self) -> Self {
        self.axis = Axis::X;
        self
    }

    /// Set the direction in which the buttons are stacked.
    pub fn axis(mut self, axis: Axis) -> Self {
        self.axis = axis;
        self
    }
}

impl<T: RadioOptions> Component for RadioButtons<T> {
    /// `true` if the value changed this frame.
    type AddResult = bool;
    type ComponentOutput = ();
    type State = T;

    fn add_to_ui(&mut self, ui: &mut Ui, selected: &mut T) -> bool {
        #[node_key] const RADIO_ROW: NodeKey;
        #[node_key] const RADIO_CIRCLE: NodeKey;
        #[node_key] const RADIO_DOT: NodeKey;
        #[node_key] const RADIO_LABEL: NodeKey;

        let mut changed = false;
        for (i, option) in T::OPTIONS.iter().enumerate() {
            if ui.is_clicked(RADIO_ROW.sibling(i)) && *option != *selected {
                *selected = *option;
                changed = true;
            }
        }

        let theme = ui.theme();

        let group = match self.axis {
            Axis::X => H_STACK.stack_spacing(16.0),
            Axis::Y => V_STACK.stack_spacing(0.0),
        }.accessibility_role(AccessKitRole::RadioGroup);

        let row = H_STACK
            .sense_click(true)
            .focusable(true)
            .hover_cursor_icon(CursorIcon::Pointer)
            .accessibility_role(AccessKitRole::RadioButton)
            .stack_spacing(8.0)
            .position_x(Pos::Start)
            .padding(2.0);

        let circle = PANEL
            .size_symm(Size::Pixels(24.0))
            .padding(6.0)
            .fill(theme.surface_alt)
            .stroke(1.5)
            .stroke_fill(theme.border)
            .shape(Shape::Circle)
            .absorbs_clicks(false);

        let dot = PANEL
            .size_symm(Size::Fill)
            .padding(0.0)
            .fill(theme.primary)
            .shape(Shape::Circle)
            .absorbs_clicks(false);

        ui.add(group).nest(|| {
            for (i, option) in T::OPTIONS.iter().enumerate() {
                let checked = *option == *selected;
                let row = row.accessibility_toggled(checked).key(RADIO_ROW.sibling(i));
                ui.add(row).nest(|| {
                    ui.add(circle.key(RADIO_CIRCLE.sibling(i))).nest(|| {
                        if checked {
                            ui.add(dot.key(RADIO_DOT.sibling(i)));
                        }
                    });
                    ui.add(TEXT.text(option.label()).key(RADIO_LABEL.sibling(i)));
                });
            }
        });

        changed
    }
}
