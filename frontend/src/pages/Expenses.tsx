
import { useEffect, useState, type FormEvent } from 'react';
import { Link } from 'react-router-dom';
import { supabase } from '../lib/supabase';
import './Expenses.css';

type ExpenseType = 'individual' | 'group';
type SplitType = 'equal' | 'custom';

type ChargeSheetUser = {
  id: string;
  full_name: string;
};

type ExpenseGroup = {
  group_id: string;
  group_name: string;
  description: string | null;
  created_by: string;
  is_creator: boolean;
};

type GroupMember = {
  user_id: string;
  display_name: string;
};

export default function Expenses() {
  const [title, setTitle] = useState('');
  const [description, setDescription] = useState('');
  const [amount, setAmount] = useState('');
  const [type, setType] = useState<ExpenseType>('individual');
  const [splitType, setSplitType] = useState<SplitType>('equal');

  const [users, setUsers] = useState<ChargeSheetUser[]>([]);
  const [groups, setGroups] = useState<ExpenseGroup[]>([]);
  const [groupMembers, setGroupMembers] = useState<GroupMember[]>([]);

  const [selectedGroupId, setSelectedGroupId] = useState('');
  const [selectedParticipantIds, setSelectedParticipantIds] =
    useState<string[]>([]);
  const [currentUserId, setCurrentUserId] = useState('');
  const [includeSelf, setIncludeSelf] = useState(true);
  const [payerId, setPayerId] = useState('');
  const [showCreateGroup, setShowCreateGroup] = useState(false);
  const [newGroupName, setNewGroupName] = useState('');
  const [newGroupDescription, setNewGroupDescription] = useState('');
  const [creatingGroup, setCreatingGroup] = useState(false);
  const [membersToAdd, setMembersToAdd] = useState<string[]>([]);
  const [addingMembers, setAddingMembers] = useState(false);
  const [customAmounts, setCustomAmounts] = useState<Record<string, string>>(
    {},
  );

  const [usersLoading, setUsersLoading] = useState(true);
  const [groupsLoading, setGroupsLoading] = useState(true);
  const [membersLoading, setMembersLoading] = useState(false);
  const [busy, setBusy] = useState(false);

  const [message, setMessage] = useState('');
  const [errorMessage, setErrorMessage] = useState('');

  const participants =
    type === 'group'
      ? groupMembers.map(member => ({
          id: member.user_id,
          full_name: member.display_name,
        }))
      : users;

  const availablePayers = participants;
  const selectedParticipants = participants.filter(person =>
    selectedParticipantIds.includes(person.id) ||
    (includeSelf && person.id === currentUserId),
  );

  const totalAmount = Number(amount);
  const validAmount =
    amount.trim() !== '' &&
    Number.isFinite(totalAmount) &&
    totalAmount > 0 &&
    totalAmount <= 9999999999.99 &&
    Math.round(totalAmount * 100) === totalAmount * 100;

  const customTotalCents = selectedParticipants.reduce((sum, person) => {
    const value = customAmounts[person.id];

    if (value === undefined || value.trim() === '') return sum;

    const numericValue = Number(value);

    if (!Number.isFinite(numericValue) || numericValue < 0) return sum;

    return sum + Math.round(numericValue * 100);
  }, 0);

  const expectedTotalCents = validAmount
    ? Math.round(totalAmount * 100)
    : 0;

  const customAmountsValid =
    selectedParticipants.length > 0 &&
    selectedParticipants.every(person => {
      const value = customAmounts[person.id];

      return (
        value !== undefined &&
        value.trim() !== '' &&
        Number.isFinite(Number(value)) &&
        Number(value) >= 0 &&
        Number(value) <= 9999999999.99 &&
        Math.round(Number(value) * 100) === Number(value) * 100
      );
    }) &&
    customTotalCents === expectedTotalCents;

  useEffect(() => {
    let cancelled = false;

    async function loadInitialData() {
      setUsersLoading(true);
      setGroupsLoading(true);

      const [
        { data: authData },
        { data: userData, error: userError },
        { data: groupData, error: groupError },
      ] = await Promise.all([
        supabase.auth.getUser(),
        supabase.rpc('get_charge_sheet_users'),
        supabase.rpc('get_my_groups'),
      ]);

      if (cancelled) return;

      if (userError) {
        setErrorMessage(`Could not load registered users: ${userError.message}`);
      } else {
        const registeredUsers = (userData ?? []) as ChargeSheetUser[];
        const currentUser = authData.user;
        setCurrentUserId(currentUser?.id ?? '');

        // Include the signed-in user as an optional participant and payer.
        // Individual expenses do not require group membership.
        if (currentUser) {
          const metadata = currentUser.user_metadata ?? {};
          const ownName =
            metadata.full_name ||
            metadata.name ||
            currentUser.email ||
            'You';

          const self: ChargeSheetUser = {
            id: currentUser.id,
            full_name: `${ownName} (You)`,
          };

          setUsers([
            self,
            ...registeredUsers.filter(user => user.id !== currentUser.id),
          ]);
        } else {
          setUsers(registeredUsers);
        }
      }

      if (groupError) {
        setErrorMessage(previous =>
          previous
            ? `${previous} Groups: ${groupError.message}`
            : `Could not load groups: ${groupError.message}`,
        );
      } else {
        setGroups((groupData ?? []) as ExpenseGroup[]);
      }

      setUsersLoading(false);
      setGroupsLoading(false);
    }

    void loadInitialData();

    return () => {
      cancelled = true;
    };
  }, []);

  useEffect(() => {
    let cancelled = false;

    async function loadGroupMembers() {
      if (type !== 'group' || !selectedGroupId) {
        setGroupMembers([]);
        setMembersLoading(false);
        return;
      }

      setMembersLoading(true);
      setErrorMessage('');

      const { data, error } = await supabase.rpc('get_group_members', {
        p_group_id: selectedGroupId,
      });

      if (cancelled) return;

      if (error) {
        setGroupMembers([]);
        setErrorMessage(`Could not load group members: ${error.message}`);
      } else {
        setGroupMembers((data ?? []) as GroupMember[]);
      }

      setMembersLoading(false);
    }

    void loadGroupMembers();

    return () => {
      cancelled = true;
    };
  }, [type, selectedGroupId]);

  function changeExpenseType(nextType: ExpenseType) {
    setType(nextType);
    setSelectedParticipantIds([]);
    setIncludeSelf(true);
    setPayerId('');
    setSelectedGroupId('');
    setGroupMembers([]);
    setCustomAmounts({});
    setSplitType('equal');
    setMessage('');
    setErrorMessage('');
  }

  function changeGroup(groupId: string) {
    setSelectedGroupId(groupId);
    setSelectedParticipantIds([]);
    setIncludeSelf(true);
    setPayerId('');
    setCustomAmounts({});
    setMembersToAdd([]);
    setMessage('');
    setErrorMessage('');
  }

  function toggleParticipant(userId: string) {
    setSelectedParticipantIds(previous => {
      if (previous.includes(userId)) {
        setCustomAmounts(current => {
          const next = { ...current };
          delete next[userId];
          return next;
        });

        return previous.filter(id => id !== userId);
      }

      return [...previous, userId];
    });

    setMessage('');
    setErrorMessage('');
  }

  function changeCustomAmount(userId: string, value: string) {
    setCustomAmounts(previous => ({
      ...previous,
      [userId]: value,
    }));
  }

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setMessage('');
    setErrorMessage('');

    if (!title.trim()) {
      setErrorMessage('Enter an expense title.');
      return;
    }

    if (!validAmount) {
      setErrorMessage(
        'Enter a valid positive amount with at most two decimal places.',
      );
      return;
    }

    if (type === 'group' && !selectedGroupId) {
      setErrorMessage('Please select a group.');
      return;
    }

    if (selectedParticipants.length === 0) {
      setErrorMessage('Select at least one participant.');
      return;
    }

    if (!payerId) {
      setErrorMessage('Select the person who paid the full expense.');
      return;
    }

    const effectiveParticipantIds = [
      ...new Set([
        ...selectedParticipantIds,
        ...(includeSelf && participants.some(person => person.id === currentUserId)
          ? [currentUserId]
          : []),
      ]),
    ];

    if (effectiveParticipantIds.length === 0) {
      setErrorMessage('Select at least one person to share the expense.');
      return;
    }

    if (splitType === 'custom' && !customAmountsValid) {
      setErrorMessage(
        'Enter a valid amount for each participant. The amounts must add up exactly to the total expense.',
      );
      return;
    }

    setBusy(true);

    try {
      const customSplits =
        splitType === 'custom'
          ? effectiveParticipantIds.map(userId => ({
              user_id: userId,
              amount: Number(customAmounts[userId]),
            }))
          : null;

      const { data, error } = await supabase.rpc('create_shared_expense', {
        p_title: title.trim(),
        p_description: description.trim() || null,
        p_total_amount: totalAmount,
        p_expense_type: type,
        p_group_id: type === 'group' ? selectedGroupId : null,
        p_payer_id: payerId,
        p_participant_ids: selectedParticipantIds,
        p_split_type: splitType,
        p_custom_splits: customSplits,
      });

      if (error) throw error;

      setMessage(
        `Expense created successfully. Reference: ${data}. ChargeSheets have been generated for participants who owe the initial payer.`,
      );

      setTitle('');
      setDescription('');
      setAmount('');
      setType('individual');
      setSplitType('equal');
      setSelectedGroupId('');
      setSelectedParticipantIds([]);
      setIncludeSelf(true);
      setPayerId('');
      setCustomAmounts({});
      setGroupMembers([]);
    } catch (error) {
      setErrorMessage(
        error instanceof Error
          ? error.message
          : 'Could not create the shared expense.',
      );
    } finally {
      setBusy(false);
    }
  }

  async function handleAddGroupMembers() {
    if (!selectedGroupId || membersToAdd.length === 0) {
      setErrorMessage('Choose a group and at least one member to add.');
      return;
    }
    setAddingMembers(true);
    setErrorMessage('');
    try {
      for (const userId of membersToAdd) {
        const { error } = await supabase.rpc('add_group_member', {
          p_group_id: selectedGroupId,
          p_user_id: userId,
        });
        if (error) throw error;
      }
      const { data, error } = await supabase.rpc('get_group_members', {
        p_group_id: selectedGroupId,
      });
      if (error) throw error;
      setGroupMembers((data ?? []) as GroupMember[]);
      setMembersToAdd([]);
      setMessage('Group members added successfully.');
    } catch (error) {
      setErrorMessage(error instanceof Error ? error.message : 'Could not add group members.');
    } finally {
      setAddingMembers(false);
    }
  }

  async function handleCreateGroup(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setErrorMessage('');
    setMessage('');
    if (!newGroupName.trim()) {
      setErrorMessage('Enter a group name.');
      return;
    }
    setCreatingGroup(true);
    try {
      const { data, error } = await supabase.rpc('create_group', {
        p_name: newGroupName.trim(),
        p_description: newGroupDescription.trim() || null,
      });
      if (error) throw error;
      const { data: groupData, error: groupError } = await supabase.rpc('get_my_groups');
      if (groupError) throw groupError;
      const refreshed = (groupData ?? []) as ExpenseGroup[];
      setGroups(refreshed);
      const createdId = typeof data === 'string' ? data : '';
      const createdGroup = refreshed.find(group => group.group_id === createdId)
        ?? refreshed.find(group => group.group_name === newGroupName.trim());
      if (createdGroup) {
        setType('group');
        setSelectedGroupId(createdGroup.group_id);
        setSelectedParticipantIds([]);
        setIncludeSelf(true);
      }
      setNewGroupName('');
      setNewGroupDescription('');
      setShowCreateGroup(false);
      setMessage('Group created successfully. You can now add members and file group expenses.');
    } catch (error) {
      setErrorMessage(error instanceof Error ? error.message : 'Could not create the group.');
    } finally {
      setCreatingGroup(false);
    }
  }

  return (
    <div className="expense-page">
      <header className="expense-topbar">
        <Link to="/dashboard" className="expense-brand">
          <span className="brand-mark">C</span>
          <span>
            Charg<span className="brand-light">Sheet</span>
          </span>
        </Link>

        <div className="topbar-right">
          <span className="secure-indicator">
            <span className="secure-dot" />
            Secure workspace
          </span>
          <Link to="/dashboard" className="back-link">
            ← Dashboard
          </Link>
        </div>
      </header>

      <main className="expense-content">
        <div className="expense-breadcrumb">
          <Link to="/dashboard">Dashboard</Link>
          <span>/</span>
          <span>New expense</span>
        </div>

        <section className="expense-heading">
          <div>
            <div className="eyebrow">EXPENSE MANAGEMENT</div>
            <h1>File a new expense</h1>
            <p>
              Record an expense and automatically calculate each person's
              share.
            </p>
          </div>
          <div className="heading-icon" aria-hidden="true">
            ↗
          </div>
        </section>

        <div className="expense-layout">
          <section className="expense-form-card">
            <div className="card-heading">
              <div className="section-icon">＋</div>
              <div>
                <h2>Expense details</h2>
                <p>Enter the information for this expense.</p>
              </div>
              <span className="required-note">* Required</span>
            </div>

            <form onSubmit={handleSubmit}>
              <div className="field-group">
                <label htmlFor="expense-title">
                  Expense title <span>*</span>
                </label>
                <input
                  id="expense-title"
                  type="text"
                  placeholder="e.g. Dinner with the team"
                  value={title}
                  onChange={event => setTitle(event.target.value)}
                  maxLength={150}
                  required
                  disabled={busy}
                />
                <small>Give this expense a short, recognisable name.</small>
              </div>

              <div className="field-group">
                <label htmlFor="expense-description">Description</label>
                <textarea
                  id="expense-description"
                  placeholder="Add context, details, or a note..."
                  value={description}
                  onChange={event => setDescription(event.target.value)}
                  rows={4}
                  maxLength={1000}
                  disabled={busy}
                />
                <div className="field-footer">
                  <small>Optional, but useful for keeping records.</small>
                  <small>{description.length}/1000</small>
                </div>
              </div>

              <div className="field-group">
                <label>Expense type <span>*</span></label>
                <div className="expense-type-options">
                  <button
                    type="button"
                    className={`type-option ${type === 'individual' ? 'selected' : ''}`}
                    onClick={() => changeExpenseType('individual')}
                    aria-pressed={type === 'individual'}
                    disabled={busy}
                  >
                    <span className="type-icon">◉</span>
                    <span className="type-copy">
                      <strong>Individual</strong>
                      <small>
                        Select any registered users, with or without a group.
                      </small>
                    </span>
                    <span className="type-radio" />
                  </button>

                  <button
                    type="button"
                    className={`type-option ${type === 'group' ? 'selected' : ''}`}
                    onClick={() => changeExpenseType('group')}
                    aria-pressed={type === 'group'}
                    disabled={busy}
                  >
                    <span className="type-icon">♧</span>
                    <span className="type-copy">
                      <strong>Group expense</strong>
                      <small>Share an expense with members of a group.</small>
                    </span>
                    <span className="type-radio" />
                  </button>
                </div>
              </div>

              {type === 'group' && (
                <div className="field-group">
                  <label htmlFor="expense-group">
                    Select group <span>*</span>
                  </label>
                  <select
                    id="expense-group"
                    value={selectedGroupId}
                    onChange={event => changeGroup(event.target.value)}
                    disabled={groupsLoading || busy}
                    required
                  >
                    <option value="">
                      {groupsLoading ? 'Loading groups…' : 'Choose a group'}
                    </option>
                    {groups.map(group => (
                      <option key={group.group_id} value={group.group_id}>
                        {group.group_name}
                      </option>
                    ))}
                  </select>

                  {!groupsLoading && groups.length === 0 && (
                    <small>
                      You don't belong to any groups yet. Create a group first
                      to file a group expense.
                    </small>
                  )}
                </div>
              )}

              {type === 'group' && selectedGroupId && (
                <div className="field-group">
                  <label>Add registered members to this group</label>
                  <div className="participant-list">
                    {users
                      .filter(person => !groupMembers.some(member => member.user_id === person.id))
                      .map(person => (
                        <label key={person.id} className="participant-option">
                          <input
                            type="checkbox"
                            checked={membersToAdd.includes(person.id)}
                            onChange={event => setMembersToAdd(previous =>
                              event.target.checked
                                ? [...previous, person.id]
                                : previous.filter(id => id !== person.id)
                            )}
                            disabled={busy || addingMembers}
                          />
                          <span>{person.full_name}</span>
                        </label>
                      ))}
                  </div>
                  <button
                    type="button"
                    className="cancel-button"
                    onClick={() => void handleAddGroupMembers()}
                    disabled={busy || addingMembers || membersToAdd.length === 0}
                  >
                    {addingMembers ? 'Adding members…' : `Add selected members (${membersToAdd.length})`}
                  </button>
                </div>
              )}

              {type === 'group' && (
                <div className="field-group">
                  <button
                    type="button"
                    className="cancel-button"
                    onClick={() => setShowCreateGroup(value => !value)}
                    disabled={busy || creatingGroup}
                  >
                    {showCreateGroup ? 'Cancel group creation' : '+ Create a group'}
                  </button>
                  {showCreateGroup && (
                    <form onSubmit={handleCreateGroup} className="field-group">
                      <label htmlFor="new-group-name">Group name <span>*</span></label>
                      <input
                        id="new-group-name"
                        value={newGroupName}
                        onChange={event => setNewGroupName(event.target.value)}
                        placeholder="e.g. Movie Group"
                        maxLength={100}
                        required
                        disabled={creatingGroup}
                      />
                      <label htmlFor="new-group-description">Description</label>
                      <textarea
                        id="new-group-description"
                        value={newGroupDescription}
                        onChange={event => setNewGroupDescription(event.target.value)}
                        placeholder="Optional group description"
                        maxLength={500}
                        rows={2}
                        disabled={creatingGroup}
                      />
                      <button type="submit" className="submit-expense" disabled={creatingGroup}>
                        {creatingGroup ? 'Creating group…' : 'Create group'}
                      </button>
                    </form>
                  )}
                </div>
              )}

              <div className="field-group">
                <label>
                  Participants <span>*</span>
                </label>
                <small>
                  {type === 'individual'
                    ? 'Select any registered users. They do not need to share a group.'
                    : 'Select the group members who will share this expense.'}
                </small>

                {((type === 'individual' && usersLoading) ||
                  (type === 'group' &&
                    (!selectedGroupId || membersLoading))) && (
                  <p>
                    {type === 'individual'
                      ? 'Loading registered users…'
                      : !selectedGroupId
                        ? 'Choose a group to view its members.'
                        : 'Loading group members…'}
                  </p>
                )}

                {participants.some(person => person.id === currentUserId) && (
                  <label className="participant-option">
                    <input
                      type="checkbox"
                      checked={includeSelf}
                      onChange={event => {
                        setIncludeSelf(event.target.checked);
                        setCustomAmounts(current => {
                          const next = { ...current };
                          if (!event.target.checked) delete next[currentUserId];
                          return next;
                        });
                      }}
                      disabled={busy}
                    />
                    <span>Include yourself in the split</span>
                  </label>
                )}

                {!(type === 'individual' && usersLoading) &&
                  !(type === 'group' &&
                    (!selectedGroupId || membersLoading)) && (
                    <div className="participant-list">
                      {participants.filter(person => person.id !== currentUserId).map(person => (
                        <label
                          key={person.id}
                          className="participant-option"
                        >
                          <input
                            type="checkbox"
                            checked={selectedParticipantIds.includes(person.id)}
                            onChange={() => toggleParticipant(person.id)}
                            disabled={busy}
                          />
                          <span>{person.full_name}</span>
                        </label>
                      ))}

                      {participants.length === 0 && (
                        <small>
                          {type === 'group'
                            ? 'No members were found in this group.'
                            : 'No registered users found.'}
                        </small>
                      )}
                    </div>
                  )}

                <small>
                  Selected: {selectedParticipantIds.length} participant(s)
                </small>
              </div>

              <div className="field-group">
                <label htmlFor="expense-payer">
                  Who paid the full expense? <span>*</span>
                </label>
                <select
                  id="expense-payer"
                  value={payerId}
                  onChange={event => setPayerId(event.target.value)}
                  required
                  disabled={busy || selectedParticipants.length === 0}
                >
                  <option value="">Select the initial payer</option>
                  {availablePayers.map(person => (
                    <option key={person.id} value={person.id}>
                      {person.full_name}
                    </option>
                  ))}
                </select>
                <small>
                  The payer is independent of the participant list. You can exclude the payer from the split and still record them as the person who paid.
                </small>
              </div>

              <div className="field-group">
                <label htmlFor="expense-amount">
                  Total amount <span>*</span>
                </label>
                <div className="amount-input">
                  <span>₹</span>
                  <input
                    id="expense-amount"
                    type="number"
                    min="0.01"
                    max="9999999999.99"
                    step="0.01"
                    placeholder="0.00"
                    value={amount}
                    onChange={event => setAmount(event.target.value)}
                    required
                    disabled={busy}
                  />
                  <span className="currency-tag">INR</span>
                </div>
                <small>Enter the total amount in Indian rupees.</small>
              </div>

              <div className="field-group">
                <label>Split method <span>*</span></label>
                <div className="expense-type-options">
                  <button
                    type="button"
                    className={`type-option ${splitType === 'equal' ? 'selected' : ''}`}
                    onClick={() => setSplitType('equal')}
                    aria-pressed={splitType === 'equal'}
                    disabled={busy}
                  >
                    <span className="type-icon">÷</span>
                    <span className="type-copy">
                      <strong>Equal split</strong>
                      <small>Divide the amount equally among participants.</small>
                    </span>
                    <span className="type-radio" />
                  </button>

                  <button
                    type="button"
                    className={`type-option ${splitType === 'custom' ? 'selected' : ''}`}
                    onClick={() => setSplitType('custom')}
                    aria-pressed={splitType === 'custom'}
                    disabled={busy}
                  >
                    <span className="type-icon">₹</span>
                    <span className="type-copy">
                      <strong>Custom split</strong>
                      <small>Enter a different share for each participant.</small>
                    </span>
                    <span className="type-radio" />
                  </button>
                </div>
              </div>

              {splitType === 'equal' &&
                validAmount &&
                selectedParticipants.length > 0 && (
                  <div className="field-group">
                    <strong>Estimated shares</strong>
                    {selectedParticipants.map(person => {
                      const totalCents = Math.round(totalAmount * 100);
                      const baseCents = Math.floor(
                        totalCents / selectedParticipants.length,
                      );
                      const remainder =
                        totalCents % selectedParticipants.length;
                      const sortedIds = selectedParticipants
                        .map(item => item.id)
                        .sort();
                      const extraCent =
                        sortedIds.indexOf(person.id) < remainder ? 1 : 0;
                      const shareCents = baseCents + extraCent;

                      return (
                        <div className="summary-row" key={person.id}>
                          <span>{person.full_name}</span>
                          <strong>
                            ₹{(shareCents / 100).toLocaleString('en-IN', {
                              minimumFractionDigits: 2,
                              maximumFractionDigits: 2,
                            })}
                          </strong>
                        </div>
                      );
                    })}
                  </div>
                )}

              {splitType === 'custom' && (
                <div className="field-group">
                  <label>Custom amounts <span>*</span></label>
                  <small>
                    The shares must add up exactly to the total amount.
                  </small>

                  {selectedParticipants.map(person => (
                    <div className="field-group" key={person.id}>
                      <label htmlFor={`custom-${person.id}`}>
                        {person.full_name}
                      </label>
                      <div className="amount-input">
                        <span>₹</span>
                        <input
                          id={`custom-${person.id}`}
                          type="number"
                          min="0"
                          max="9999999999.99"
                          step="0.01"
                          placeholder="0.00"
                          value={customAmounts[person.id] ?? ''}
                          onChange={event =>
                            changeCustomAmount(person.id, event.target.value)
                          }
                          disabled={busy}
                          required
                        />
                      </div>
                    </div>
                  ))}

                  <div className="summary-row">
                    <span>Custom shares total</span>
                    <strong>
                      ₹{(customTotalCents / 100).toLocaleString('en-IN', {
                        minimumFractionDigits: 2,
                        maximumFractionDigits: 2,
                      })}
                    </strong>
                  </div>

                  <small>
                    {customAmountsValid
                      ? '✓ Custom shares match the total.'
                      : `Remaining: ₹${((expectedTotalCents - customTotalCents) / 100).toLocaleString('en-IN', {
                          minimumFractionDigits: 2,
                          maximumFractionDigits: 2,
                        })}`}
                  </small>
                </div>
              )}

              {errorMessage && (
                <div className="form-alert error-alert" role="alert">
                  <span>!</span>
                  <p>{errorMessage}</p>
                </div>
              )}

              {message && (
                <div className="form-alert success-alert" role="status">
                  <span>✓</span>
                  <div>
                    <strong>Expense recorded</strong>
                    <p>{message}</p>
                  </div>
                </div>
              )}

              <div className="form-actions">
                <Link to="/dashboard" className="cancel-button">
                  Cancel
                </Link>
                <button
                  type="submit"
                  className="submit-expense"
                  disabled={
                    busy ||
                    usersLoading ||
                    (type === 'group' &&
                      (groupsLoading ||
                        membersLoading ||
                        !selectedGroupId)) ||
                    selectedParticipants.length === 0 ||
                    !payerId ||
                    (splitType === 'custom' && !customAmountsValid)
                  }
                >
                  {busy ? 'Saving expense…' : 'Save expense'}
                  {!busy && <span>→</span>}
                </button>
              </div>
            </form>
          </section>

          <aside className="expense-sidebar">
            <section className="summary-card">
              <div className="summary-label">EXPENSE SUMMARY</div>
              <div className="summary-amount">
                ₹
                {validAmount
                  ? totalAmount.toLocaleString('en-IN', {
                      minimumFractionDigits: 2,
                      maximumFractionDigits: 2,
                    })
                  : '0.00'}
              </div>
              <div className="summary-caption">Total expense amount</div>

              <div className="summary-divider" />

              <div className="summary-row">
                <span>Expense type</span>
                <strong>{type === 'individual' ? 'Individual' : 'Group'}</strong>
              </div>

              {type === 'group' && selectedGroupId && (
                <div className="summary-row">
                  <span>Group</span>
                  <strong>
                    {groups.find(group => group.group_id === selectedGroupId)
                      ?.group_name ?? 'Selected group'}
                  </strong>
                </div>
              )}

              <div className="summary-row">
                <span>Participants</span>
                <strong>{selectedParticipants.length}</strong>
              </div>

              <div className="summary-row">
                <span>Split method</span>
                <strong>{splitType === 'equal' ? 'Equal' : 'Custom'}</strong>
              </div>

              <div className="summary-row">
                <span>Currency</span>
                <strong>INR (₹)</strong>
              </div>

              <div className="summary-row">
                <span>Initial status</span>
                <span className="draft-badge">Submitted</span>
              </div>
            </section>

            <section className="info-card">
              <div className="info-icon">✦</div>
              <h3>Automatic calculations</h3>
              <p>
                ChargSheet records each participant's share and creates
                ChargeSheets for participants who owe the initial payer.
              </p>
            </section>

            <div className="privacy-note">
              <span>♧</span>
              <p>
                <strong>Your records, protected.</strong>
                <br />
                Only authorised users can access expense records according to
                your account permissions.
              </p>
            </div>
          </aside>
        </div>

        <footer className="expense-footer">
          <span>ChargSheet</span>
          <span>Expense tracking, made clearer.</span>
        </footer>
      </main>
    </div>
  );
}
