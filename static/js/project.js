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
//
// The viewer is one tab stop. Tabbing to it draws a focus ring but leaves the
// keyboard with the page, so Tab moves on. Space or Enter starts the project
// and hands it the keyboard (Tab included); pressing Escape twice takes the
// keyboard back. Clicking the stage hands the keyboard over directly.

var viewerFocusAllowedUntil = 0,
    viewerPointerFocusUntil = 0,
    playerWasUsed = false,
    projectWasStarted = false;

function guardViewerFocus (iframe) {
    var lastFocused = null;

    document.addEventListener('focusin', event => {
        if (event.target !== iframe) { lastFocused = event.target; }
    });

    // Tab is how a keyboard user sends focus to the viewer.
    document.addEventListener('keydown', event => {
        if (event.key === 'Tab') {
            viewerFocusAllowedUntil = Date.now() + 1000;
        }
    }, true);

    function isTextField (element) {
        return !!element && element !== iframe && (
            element.isContentEditable ||
            element.matches('input, textarea, select')
        );
    };

    function protect () {
        var viewer, proto, focus;
        try {
            viewer = iframe.contentWindow;
            proto = viewer.HTMLElement.prototype;
        } catch (err) {
            return;
        }

        function showRing (shown) {
            iframe.classList.toggle('keyboard-focus', shown);
        };

        // Snap! takes focus while it loads. Later arrivals are the user's
        // doing (Tab from this or a host page, F6, a screen reader, ...).
        function giveBack () {
            var loading = Date.now() -
                    (viewer.document.focusGuardedAt || 0) < 3000;
            if (!loading ||
                    !viewer.document.hasFocus() ||
                    viewer.lastUserAction ||
                    Date.now() < viewerFocusAllowedUntil) {
                return false;
            }
            if (viewer.document.activeElement) {
                viewer.document.activeElement.blur();
            }
            if (lastFocused && lastFocused.isConnected) {
                lastFocused.focus({ preventScroll: true });
            } else {
                iframe.blur();
            }
            return true;
        };

        // The window can outlive the iframe's first, blank document.
        if (!proto.focus.isGuarded) {
            var lastEscape = 0,
                swallowedKey = null;

            function userActed () {
                viewer.lastUserAction = Date.now();
                playerWasUsed = true;
            };
            ['pointerdown', 'mousedown', 'touchstart', 'keydown'].forEach(
                name => viewer.addEventListener(name, userActed, true)
            );

            // A click or tap on the stage hands the keyboard to the project.
            ['pointerdown', 'mousedown', 'touchstart'].forEach(
                name => viewer.addEventListener(name, () => {
                    viewer.lastPointerDown = Date.now();
                    viewer.hasKeyboard = true;
                    viewer.keyboardReleased = false;
                    showRing(false);
                }, true)
            );

            viewer.addEventListener('keydown', event => {
                var now = Date.now(),
                    modified = event.ctrlKey || event.metaKey || event.altKey;

                if (viewer.hasKeyboard) {
                    // Escape twice gives the keyboard back to the page. The
                    // project still receives the first press.
                    if (event.key === 'Escape' && !modified && !event.repeat) {
                        if (now - lastEscape < 600) {
                            lastEscape = 0;
                            viewer.hasKeyboard = false;
                            viewer.keyboardReleased = true;
                            swallowedKey = event.key;
                            showRing(true);
                            event.preventDefault();
                            event.stopPropagation();
                        } else {
                            lastEscape = now;
                        }
                    }
                    return;
                }

                // On the tab stop: Snap! sees no keys, so Tab moves on.
                event.stopPropagation();
                if (modified || event.key === 'Tab') { return; }
                if (event.key === ' ' || event.key === 'Enter') {
                    event.preventDefault();
                    if (event.repeat) { return; }
                    swallowedKey = event.key;
                    viewer.hasKeyboard = true;
                    viewer.keyboardReleased = false;
                    try {
                        // Don't restart a project that is already going.
                        if (!projectWasStarted && !viewer.world.children[0]
                                .stage.threads.processes.length) {
                            runProject({ detail: 0, shiftKey: false });
                        }
                    } catch (err) {
                        // The project hasn't finished loading.
                    }
                } else if (event.key.length === 1) {
                    // Keep typing out of Snap!'s hidden text area.
                    event.preventDefault();
                }
            }, true);

            ['keypress', 'keyup', 'input'].forEach(name => {
                viewer.addEventListener(name, event => {
                    var swallow = !viewer.hasKeyboard ||
                            (name !== 'input' && event.key === swallowedKey);
                    if (name === 'keyup' && event.key === swallowedKey) {
                        swallowedKey = null;
                    }
                    if (swallow) { event.stopPropagation(); }
                }, true);
            });

            viewer.addEventListener('focusin', () => {
                var now = Date.now();
                // TODO: Remove once the next Snap! release is deployed
                // (Snap! then no longer takes focus when it loads).
                if (giveBack()) { return; }
                showRing(
                    now - (viewer.lastPointerDown || 0) > 1000 &&
                        now > viewerPointerFocusUntil
                );
            });

            viewer.addEventListener('blur', () => {
                setTimeout(() => {
                    if (viewer.document.hasFocus()) { return; }
                    showRing(false);
                    // Focus moved elsewhere on the page, not to another
                    // window: the project gives up the keyboard.
                    if (document.hasFocus()) {
                        viewer.hasKeyboard = false;
                        viewer.keyboardReleased = false;
                    }
                });
            });

            // Ignore script-driven focus the user didn't ask for.
            focus = proto.focus;
            proto.focus = function () {
                var now = Date.now(),
                    // A text prompt (e.g. an "ask" block) may take focus once
                    // the user has used the player, unless they are typing
                    // somewhere else on the page. An embed can't see its
                    // host page, so there focus must already be in the embed.
                    prompting = viewer.isOpeningEditor && (
                        viewer.document.hasFocus() || (
                            playerWasUsed &&
                                (window === window.top ||
                                    document.hasFocus()) &&
                                !isTextField(document.activeElement)
                        )
                    );
                if (prompting) {
                    // Escape twice stays in force until the user undoes it.
                    if (!viewer.keyboardReleased) { viewer.hasKeyboard = true; }
                    viewerFocusAllowedUntil = now + 1000;
                }
                if (viewer.document.hasFocus() ||
                        now - (viewer.lastUserAction || 0) < 1000 ||
                        now < viewerFocusAllowedUntil) {
                    return focus.apply(this, arguments);
                }
            };
            proto.focus.isGuarded = true;
        }

        // Snap! defines WorldMorph only once its own document has loaded.
        if (viewer.WorldMorph && !viewer.WorldMorph.prototype.edit.isGuarded) {
            var edit = viewer.WorldMorph.prototype.edit;
            viewer.WorldMorph.prototype.edit = function () {
                viewer.isOpeningEditor = true;
                try {
                    return edit.apply(this, arguments);
                } finally {
                    viewer.isOpeningEditor = false;
                }
            };
            viewer.WorldMorph.prototype.edit.isGuarded = true;
        }

        if (viewer.document.isFocusGuarded) { return; }
        viewer.document.isFocusGuarded = true;
        viewer.document.focusGuardedAt = Date.now();

        // TODO: Remove the autofocus and label fixes below once the next
        // Snap! release is deployed (Snap! then handles both itself).
        function noAutofocus (element) {
            element.removeAttribute('autofocus');
        };
        viewer.document.querySelectorAll('[autofocus]').forEach(noAutofocus);
        // Focus may have landed before this ran.
        giveBack();

        function oneTabStop () {
            var keyboard = viewer.document.getElementById('morphic_keyboard');
            if (keyboard && !keyboard.hasAttribute('aria-label')) {
                keyboard.setAttribute('aria-label',
                    'Snap! project. Press Space or Enter to start it and ' +
                    'send it your keys. Press Escape twice to stop sending ' +
                    'keys.');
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
        viewerPointerFocusUntil = viewerFocusAllowedUntil;
        world.worldCanvas.ownerDocument.defaultView.hasKeyboard = true;
        world.worldCanvas.ownerDocument.defaultView.keyboardReleased = false;
        world.worldCanvas.focus();
    }
};

function toggleFullScreen (event) {
    playerWasUsed = true;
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
    playerWasUsed = true;
    var iframe = document.querySelector('.embed iframe'),
        world = iframe.contentWindow.world,
        ide = world.children[0];
    if (event.shiftKey) {
        ide.toggleFastTracking();
    } else {
        ide.stage.threads.pauseCustomHatBlocks = false;
        ide.runScripts();
        projectWasStarted = true;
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
    playerWasUsed = true;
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
    playerWasUsed = true;
    var iframe = document.querySelector('.embed iframe'),
        ide = iframe.contentWindow.world.children[0];
    ide.stopAllScripts();
    projectWasStarted = false;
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
