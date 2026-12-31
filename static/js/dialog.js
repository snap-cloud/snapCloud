// Dialogs
// =======
//
// alert, confirm, prompt and dialog, all drawn as Bootstrap modals.
//
// These replace the browser's own blocking dialogs, so none of them returns a
// value: they take callbacks instead.
//
//   alert(html, [options], [onClose])
//   confirm(html, onSuccess, [options])
//   prompt(title, onSuccess, onCancel)
//   dialog(title, body, onSuccess, onCancel, onOpen)
//
// Only one dialog is on screen at a time. One requested while another is open
// (for example from an onSuccess callback) waits for that one to close.
//
// This is loaded at the end of the page, after Bootstrap and the
// #dialog-template markup (views/layout/dialog.etlua) it depends on.

var Dialog = {
    template: document.getElementById('dialog-template'),
    queue: [],
    current: null,
    count: 0
};

// Options:
//   title      HTML string
//   body       HTML string, or a DOM node
//   okText     HTML string, replaces the localized "Ok"
//   cancelText HTML string, replaces the localized "Cancel"
//   showCancel whether the dialog has a cancel button
//   static     if true, clicking outside the dialog doesn't dismiss it
//   role       ARIA role, defaults to "dialog"
//   onAccept   called with the dialog element as `this` when the user accepts
//   onCancel   called when the dialog is dismissed in any other way
//   onOpen     called once the dialog contents are in the page
//   focus      element to focus when shown (defaults to the first form field
//              in the body, or else the ok button)
Dialog.open = function (options) {
    Dialog.queue.push(options);
    Dialog.showNext();
};

Dialog.showNext = function () {
    if (Dialog.current || !Dialog.queue.length) { return; }
    Dialog.show(Dialog.queue.shift());
};

Dialog.build = function (options) {
    var element = Dialog.template.content.firstElementChild.cloneNode(true),
        title = element.querySelector('.modal-title'),
        body = element.querySelector('.modal-body');

    title.id = 'dialog-title-' + (++Dialog.count);
    title.innerHTML = options.title || '';
    element.setAttribute('aria-labelledby', title.id);
    if (options.role) { element.setAttribute('role', options.role); }

    if (options.body instanceof Node) {
        body.appendChild(options.body);
    } else {
        body.innerHTML = options.body === undefined ? '' : options.body;
    }

    if (options.okText) {
        element.querySelector('.button-done').innerHTML = options.okText;
    }
    if (!options.showCancel) {
        element.querySelector('.button-cancel').remove();
    } else if (options.cancelText) {
        element.querySelector('.button-cancel').innerHTML = options.cancelText;
    }

    return element;
};

Dialog.show = function (options) {
    var element = Dialog.build(options),
        doneButton = element.querySelector('.button-done'),
        modal = new bootstrap.Modal(
            element,
            { backdrop: options.static ? 'static' : true }
        ),
        finished = false;

    // Runs the right callback, exactly once, however the dialog was closed.
    function finish (accepted) {
        var callback = accepted ? options.onAccept : options.onCancel;
        if (finished) { return; }
        finished = true;
        if (callback) { callback.call(element); }
    };

    function accept () {
        if (finished) { return; }
        try {
            finish(true);
        } finally {
            modal.hide();
        }
    };

    doneButton.addEventListener('click', accept);

    // Enter accepts, like it did in the old dialogs, except where it already
    // means something else. (Escape is handled by Bootstrap.)
    element.addEventListener('keydown', function (event) {
        if (event.key !== 'Enter' || event.isComposing ||
                event.target.closest('textarea, button, a, select')) {
            return;
        }
        event.preventDefault();
        accept();
    });

    // Forms inside a dialog are only there for their fields.
    element.addEventListener('submit', function (event) {
        event.preventDefault();
    });

    // Escape, the close button, cancel and clicking outside all end up here.
    element.addEventListener('hide.bs.modal', function () { finish(false); });

    element.addEventListener('shown.bs.modal', function () {
        var target = options.focus || element.querySelector(
            '.modal-body input:not([type=hidden]):not([readonly]), ' +
            '.modal-body select, .modal-body textarea:not([readonly])'
        ) || doneButton;
        target.focus();
    });

    element.addEventListener('hidden.bs.modal', function () {
        modal.dispose();
        element.remove();
        Dialog.current = null;
        Dialog.showNext();
    });

    Dialog.current = element;
    document.body.appendChild(element);
    if (options.onOpen) { options.onOpen.call(element); }
    modal.show();
};

// alert(html, [options], [onClose])
// options: { title: html, button: html }
// onClose runs however the alert is dismissed.
window.alert = function (html, options, onClose) {
    if (typeof options == 'function') {
        onClose = options;
        options = null;
    }
    options = options || {};

    function closed () {
        if (typeof onClose == 'function') { onClose.call(); }
    };

    Dialog.open({
        title: options.title || Dialog.template.dataset.alertTitle,
        body: html,
        okText: options.button,
        role: 'alertdialog',
        onAccept: closed,
        onCancel: closed
    });
};

// confirm(html, onSuccess, [options])
// options: { title: html, done: html, cancel: html }
// onSuccess only runs if the user accepts. A callback object with success
// and cancel functions is also accepted.
window.confirm = function (html, onSuccess, options) {
    var callbacks = (onSuccess && typeof onSuccess == 'object')
            ? onSuccess
            : { success: onSuccess };

    function text (option) {
        return (option && typeof option == 'object') ? option.text : option;
    };

    options = options || {};

    Dialog.open({
        title: options.title || Dialog.template.dataset.confirmTitle,
        body: html,
        okText: text(options.done),
        cancelText: text(options.cancel),
        showCancel: true,
        static: true,
        onAccept: function () {
            if (typeof callbacks.success == 'function') {
                callbacks.success.call(options, true);
            }
        },
        onCancel: function () {
            if (typeof callbacks.cancel == 'function') {
                callbacks.cancel.call(options);
            }
        }
    });
};

// prompt(title, onSuccess, onCancel)
// title is plain text. onSuccess gets the text the user typed.
window.prompt = function (title, onSuccess, onCancel) {
    var input = document.createElement('input');

    input.type = 'text';
    input.className = 'form-control';
    input.setAttribute('aria-label', title);

    dialog(
        title,
        input,
        function () {
            if (onSuccess) { onSuccess.call(this, input.value); }
        },
        onCancel || nop
    );
};

// dialog(title, body, onSuccess, onCancel, onOpen)
// title is plain text. body is an HTML string (line breaks are kept) or a DOM
// node. There's only a cancel button if you pass onCancel.
function dialog (title, body, onSuccess, onCancel, onOpen) {
    Dialog.open({
        title: escapeHtml(title),
        body: (typeof body == 'string') ? body.replaceAll('\n', '<br>') : body,
        showCancel: !!onCancel,
        static: true,
        onAccept: onSuccess,
        onCancel: onCancel,
        onOpen: onOpen
    });
};

// Options for confirm() with a custom title
function confirmTitle (title) {
    return { title: title };
};
