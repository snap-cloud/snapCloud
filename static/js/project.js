function fillCollectionDescription (collection, descriptionElement) {
    var noDescriptionHTML = '<small>' +
            localizer.localize('This collection has no description') +
            '</small>';

    descriptionElement.innerHTML =
        collection.description ?
            escapeHtml(collection.description).replace(
                /(https?:\/\/[^\s,\(\)\[\]]+)/g, // good enough
                '<a href="$1" target="_blank">$1</a>') :
        noDescriptionHTML;

    descriptionElement.title =
        localizer.localize('Press Shift + Enter to enter a newline');
    if (canEditDescription(collection)) {
        new InPlaceEditor(
            descriptionElement,
            function () {
                SnapCloud.updateCollectionDescription(
                    collection.username,
                    collection.name,
                    descriptionElement.innerText,
                    function () {
                        if (descriptionElement.innerText == '') {
                            descriptionElement.innerHTML = noDescriptionHTML;
                        }
                    },
                    genericError
                );
            },
            'This collection has no description'
        );
    }
};

function setupCollectionEditorControls (collection, editorsElement) {
    var addEditorAnchor = editorsElement.querySelector('.add-editor'),
        editorListUl = editorsElement.querySelector('.editor-list');

    // set up "add editor" anchor
    addEditorAnchor.hidden = !owns(collection);
    addEditorAnchor.onclick = function () {
        var newEditorInput = editorsElement.querySelector('.new-editor');
        this.hidden = true;
        newEditorInput.placeholder = localizer.localize('Username');
        newEditorInput.value = '';
        newEditorInput.hidden = false;
        newEditorInput.classList.add('flash');
        newEditorInput.focus();
        newEditorInput.onkeypress = function (event) {
            var code = (event.keyCode ? event.keyCode : event.which);
            if (code == 13 && !event.shiftKey) {
                SnapCloud.addEditorToCollection(
                    collection.username,
                    collection.name,
                    newEditorInput.value,
                    function () {
                        var li = newEditorLi(newEditorInput.value);
                        newEditorInput.hidden = true;
                        newEditorInput.classList.remove('flash');
                        addEditorAnchor.hidden = false;

                        editorListUl.append(li);
                        li.classList.add('flash');
                    },
                    function () {
                        newEditorInput.value = '';
                        newEditorInput.classList.remove('flash');
                        newEditorInput.classList.remove('warning-flash');
                        setTimeout(
                            function () {
                                newEditorInput.classList.add('warning-flash');
                            },
                            10
                        );
                        newEditorInput.focus();
                    }
                );
            }
        };
    }

    addEditorAnchor.title =
        localizer.localize('Add an editor to this collection');
    editorListUl.title =
        localizer.localize('Users who can edit this collection');
    editorListUl.append(newEditorLi(collection.username));

    function newEditorLi (username) {
        var editorLi = document.createElement('li'),
            removeAnchor = document.createElement('a'),
            icon = document.createElement('i');

        editorLi.classList.add('editor');
        editorLi.append(userAnchor(username));

        if (owns(collection) && username !== collection.username) {
            icon.classList.add('fas');
            icon.classList.add('fa-times-circle');
            removeAnchor.classList.add('remove');
            removeAnchor.classList.add('clickable');
            removeAnchor.append(icon);
            removeAnchor.onclick = function () {
                SnapCloud.removeEditorFromCollection(
                    collection.username,
                    collection.name,
                    username,
                    function () {
                        editorLi.classList.add('warning-flash');
                        setTimeout( function () { editorLi.remove(); }, 1000);
                    },
                    genericError
                );
            };
            editorLi.append(removeAnchor);
        }
        return editorLi;
    };

    if (collection.editors && collection.editors[0]) {
        collection.editors.forEach(function (editor) {
            editorListUl.append(newEditorLi(editor.username));
        });

        if (!owns(collection) &&
            collection.editors.find(
                function (editor) {
                    return editor.username === sessionStorage.username;
                }
            )
        ) {
            // User is an editor of this collection, but doesn't own it
            editorsElement.querySelector('.unenroll').hidden = false;
        }
    }

    if (isAdmin()) {
        if (collection.free_for_all) {
            editorsElement.querySelector('.ffa').hidden = true;
            editorsElement.querySelector('.un-ffa').hidden = false;
        } else if (collection.published) {
            editorsElement.querySelector('.ffa').hidden = false;
            editorsElement.querySelector('.un-ffa').hidden = true;
        }
    }
};

// Keep the Snap! viewer from taking keyboard focus unless the user sends it
// there (click, tap, Tab, or a pointer click on a player button).

var viewerFocusAllowedUntil = 0;

function guardViewerFocus (iframe) {
    var lastFocused = null;

    document.addEventListener('focusin', event => {
        if (event.target !== iframe) { lastFocused = event.target; }
    });

    function protect () {
        var viewer, proto, focus;
        try {
            viewer = iframe.contentWindow;
            proto = viewer.HTMLElement.prototype;
        } catch (err) {
            return;
        }
        // The window can outlive the iframe's first, blank document.
        if (!proto.focus.isGuarded) {
            function userActed () { viewer.lastUserAction = Date.now(); }
            ['pointerdown', 'mousedown', 'touchstart', 'keydown'].forEach(
                name => viewer.addEventListener(name, userActed, true)
            );

            // Let Tab leave the viewer, unless Snap! is editing text.
            viewer.addEventListener('keydown', event => {
                var world = viewer.world;
                if (event.key !== 'Tab' || event.ctrlKey || event.metaKey ||
                        event.altKey) {
                    return;
                }
                if (world && world.cursor) { return; }
                event.stopPropagation();
            }, true);

            // Ignore script-driven focus the user didn't ask for.
            focus = proto.focus;
            proto.focus = function () {
                var now = Date.now();
                if (viewer.document.hasFocus() ||
                        now - (viewer.lastUserAction || 0) < 1000 ||
                        now < viewerFocusAllowedUntil) {
                    return focus.apply(this, arguments);
                }
            };
            proto.focus.isGuarded = true;
        }
        if (viewer.document.isFocusGuarded) { return; }
        viewer.document.isFocusGuarded = true;

        // TODO: Remove the autofocus and label fixes below once the next
        // Snap! release is deployed (Snap! then handles both itself).
        function giveBack (element) {
            if (viewer.document.activeElement !== element ||
                    !viewer.document.hasFocus() ||
                    viewer.lastUserAction ||
                    Date.now() < viewerFocusAllowedUntil) {
                return;
            }
            element.blur();
            if (lastFocused && lastFocused.isConnected) {
                lastFocused.focus({ preventScroll: true });
            } else {
                iframe.blur();
            }
        };
        function noAutofocus (element) {
            var hadFocus = viewer.document.hasFocus();
            element.removeAttribute('autofocus');
            if (!hadFocus) {
                giveBack(element);
                setTimeout(() => giveBack(element), 100);
            }
        };
        viewer.document.querySelectorAll('[autofocus]').forEach(noAutofocus);

        function oneTabStop () {
            var keyboard = viewer.document.getElementById('morphic_keyboard');
            if (keyboard && !keyboard.hasAttribute('aria-label')) {
                keyboard.setAttribute('aria-label',
                    'Snap! project keyboard input. Press Tab to leave.');
            }
            viewer.document.querySelectorAll('canvas[tabindex]').forEach(
                canvas => canvas.setAttribute('tabindex', '-1')
            );
        };
        oneTabStop();
        new viewer.MutationObserver(mutations => {
            mutations.forEach(mutation => {
                mutation.addedNodes.forEach(node => {
                    if (node.nodeType !== 1) { return; }
                    if (node.hasAttribute('autofocus')) { noAutofocus(node); }
                    node.querySelectorAll('[autofocus]').forEach(noAutofocus);
                });
            });
            oneTabStop();
        }).observe(viewer.document.documentElement, {
            childList: true, subtree: true
        });
    };

    iframe.addEventListener('load', protect);
    if (iframe.contentDocument &&
            iframe.contentDocument.readyState === 'complete') {
        protect();
    }
};

// Only pointer clicks (event.detail > 0) move focus to the stage.
function focusViewer (world, event) {
    if (event && event.detail > 0) {
        viewerFocusAllowedUntil = Date.now() + 1000;
        world.worldCanvas.focus();
    }
};

function toggleFullScreen (event) {
    var container = document.querySelector('.js-embed-container'),
        iframe = document.querySelector('.embed iframe'),
        world = iframe.contentWindow.world;

    if (container.classList.contains('full-screen')) {
        container.classList.remove('full-screen');
        document.body.parentElement.style = null;
        document.body.style = null;
    } else {
        container.classList.add('full-screen');
        document.body.parentElement.style.overflow = 'hidden';
        document.body.style.overflow = 'hidden';
    }
    focusViewer(world, event);
};

function runProject (event) {
    var iframe = document.querySelector('.embed iframe'),
        world = iframe.contentWindow.world,
        ide = world.children[0];
    if (event.shiftKey) {
        ide.toggleFastTracking();
    } else {
        ide.stage.threads.pauseCustomHatBlocks = false;
        ide.runScripts();
        if (ide.embedOverlay) {
            ide.embedOverlay.destroy();
            ide.embedPlayButton.destroy();
        }
    }
    focusViewer(world, event);
    refreshFlagButton(ide);
    refreshPauseButton(ide);
    refreshStopButton(ide);
};

function setControlLabel (icon, label) {
    var button = icon.closest('button');
    if (button) { button.setAttribute('aria-label', label); }
};

function refreshFlagButton (ide) {
    var button = document.querySelector('.start-button');
    if (ide.stage.isFastTracked) {
        button.classList.replace('fa-flag', 'fa-bolt');
        setControlLabel(button, 'start project (turbo mode is on)');
    } else {
        button.classList.replace('fa-bolt', 'fa-flag');
        setControlLabel(button, 'start project');
    }
};

function togglePauseProject () {
    var iframe = document.querySelector('.embed iframe'),
        world = iframe.contentWindow.world,
        ide = world.children[0];
    ide.togglePauseResume();
    refreshPauseButton(ide);
};

function refreshPauseButton (ide) {
    var button = document.querySelector('.pause-button');
    // Embeds can be made without a pause button.
    if (!button) { return; }
    if (ide.stage.threads.isPaused()) {
        button.classList.replace('fa-pause', 'fa-play');
        setControlLabel(button, 'resume project');
    } else {
        button.classList.replace('fa-play', 'fa-pause');
        setControlLabel(button, 'pause project');
    }
};

function stopProject () {
    var iframe = document.querySelector('.embed iframe'),
        ide = iframe.contentWindow.world.children[0];
    ide.stopAllScripts();
    if (ide.embedOverlay) {
        ide.embedOverlay.destroy();
        ide.embedPlayButton.destroy();
    }
    refreshStopButton(ide);
    refreshPauseButton(ide);
};

function refreshStopButton (ide) {
    var button = document.querySelector('.stop-button');
    if (ide.stage.threads.pauseCustomHatBlocks) {
        button.classList.replace('fa-octagon', 'fa-stop');
    } else {
        button.classList.replace('fa-stop', 'fa-octagon');
    }
};
